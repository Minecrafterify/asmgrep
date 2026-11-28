
#include "asmgrep.hpp"

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

using Clock = std::chrono::steady_clock;

static volatile std::size_t benchmark_sink = 0;

struct NativeMatch {
    std::size_t line_number;
    std::string text;
};

static std::string read_file(const std::string &path)
{
    std::ifstream file(path, std::ios::binary);
    if (!file)
        throw std::runtime_error("Cannot open file: " + path);

    return std::string(std::istreambuf_iterator<char>(file),
                       std::istreambuf_iterator<char>());
}

static bool line_matches(std::string_view line,
                         std::string_view pattern)
{
    return line.find(pattern) != std::string_view::npos;
}

static std::size_t native_count(std::string_view data,
                                std::string_view pattern)
{
    std::size_t matches = 0;
    std::size_t cursor = 0;

    while (cursor < data.size()) {
        const std::size_t newline = data.find('\n', cursor);
        const std::size_t end =
            newline == std::string_view::npos ? data.size() : newline;

        if (line_matches(data.substr(cursor, end - cursor), pattern))
            ++matches;

        if (newline == std::string_view::npos)
            break;

        cursor = newline + 1;
    }

    return matches;
}

static std::vector<NativeMatch> native_materialized(
    std::string_view data, std::string_view pattern)
{
    std::vector<NativeMatch> results;
    std::size_t cursor = 0;
    std::size_t line_number = 1;

    while (cursor < data.size()) {
        const std::size_t newline = data.find('\n', cursor);
        const std::size_t end =
            newline == std::string_view::npos ? data.size() : newline;

        const std::string_view line =
            data.substr(cursor, end - cursor);

        if (line_matches(line, pattern)) {
            results.push_back({
                line_number,
                std::string(line)
            });
        }

        if (newline == std::string_view::npos)
            break;

        cursor = newline + 1;
        ++line_number;
    }

    return results;
}

static std::size_t asmgrep_search(std::string_view data,
                                  std::string_view pattern)
{
    const auto results = asmgrep::search_buffer(data, pattern);
    return results.size();
}

static std::size_t consume_native(
    const std::vector<NativeMatch> &results)
{
    std::size_t checksum = results.size();

    for (const auto &match : results)
        checksum += match.line_number + match.text.size();

    return checksum;
}

template <typename Function>
static double measure_ms(Function function)
{
    const auto start = Clock::now();
    function();
    const auto end = Clock::now();

    return std::chrono::duration<double, std::milli>(
        end - start).count();
}

static double median(std::vector<double> values)
{
    std::sort(values.begin(), values.end());
    const std::size_t middle = values.size() / 2;

    if (values.size() % 2 == 0)
        return (values[middle - 1] + values[middle]) / 2.0;

    return values[middle];
}

static void print_result(const char *name,
                         std::size_t matches,
                         double milliseconds,
                         std::size_t bytes)
{
    const double mib =
        static_cast<double>(bytes) / (1024.0 * 1024.0);

    const double throughput = milliseconds > 0.0
        ? mib / (milliseconds / 1000.0)
        : 0.0;

    std::cout << std::left << std::setw(25) << name
              << " matches=" << matches
              << " median=" << std::fixed << std::setprecision(3)
              << milliseconds << " ms"
              << " throughput=" << std::setprecision(2)
              << throughput << " MiB/s\n";
}

int main(int argc, char **argv)
{
    if (argc < 3 || argc > 4) {
        std::cerr << "Usage: " << argv[0]
                  << " <file> <pattern> [rounds]\n";
        return 2;
    }

    try {
        const std::string path = argv[1];
        const std::string pattern_storage = argv[2];
        const std::string data_storage = read_file(path);

        const std::string_view data(data_storage);
        const std::string_view pattern(pattern_storage);

        const int rounds = argc == 4 ? std::atoi(argv[3]) : 7;
        constexpr int warmups = 2;

        if (rounds < 1 || rounds > 1000) {
            std::cerr << "Rounds must be between 1 and 1000\n";
            return 2;
        }

        const std::size_t count = native_count(data, pattern);
        const auto native_check = native_materialized(data, pattern);
        const auto asm_check = asmgrep::search_buffer(data, pattern);

        bool valid = count == native_check.size()
                  && count == asm_check.size();

        if (valid) {
            for (std::size_t i = 0; i < count; ++i) {
                const auto actual = asm_check[i];

                if (native_check[i].line_number != actual.line_number ||
                    native_check[i].text != actual.text) {
                    valid = false;
                    break;
                }
            }
        }

        std::cout << "File: " << path << '\n'
                  << "Bytes: " << data.size() << '\n'
                  << "Pattern: '" << pattern << "' ("
                  << pattern.size() << " bytes)\n";

        if (!valid) {
            std::cerr << "Correctness: FAIL\n"
                      << "Native count: " << count << '\n'
                      << "Native materialized: "
                      << native_check.size() << '\n'
                      << "asmgrep: " << asm_check.size() << '\n';
            return 1;
        }

        std::cout << "Correctness: PASS (" << count
                  << " matching lines; contents and line numbers verified)\n\n";

        // Warm up all three implementations.
        for (int i = 0; i < warmups; ++i) {
            benchmark_sink = native_count(data, pattern);

            {
                const auto results = native_materialized(data, pattern);
                benchmark_sink = consume_native(results);
            }

            benchmark_sink = asmgrep_search(data, pattern);
        }

        std::vector<double> count_times;
        std::vector<double> materialized_times;
        std::vector<double> asmgrep_times;

        count_times.reserve(rounds);
        materialized_times.reserve(rounds);
        asmgrep_times.reserve(rounds);

        // Rotate execution order to reduce systematic ordering bias.
        for (int i = 0; i < rounds; ++i) {
            auto run_count = [&] {
                count_times.push_back(measure_ms([&] {
                    benchmark_sink = native_count(data, pattern);
                }));
            };

            auto run_materialized = [&] {
                materialized_times.push_back(measure_ms([&] {
                    const auto results = native_materialized(data, pattern);
                    benchmark_sink = consume_native(results);
                }));
            };

            auto run_asmgrep = [&] {
                asmgrep_times.push_back(measure_ms([&] {
                    benchmark_sink = asmgrep_search(data, pattern);
                }));
            };

            switch (i % 3) {
            case 0:
                run_count();
                run_materialized();
                run_asmgrep();
                break;
            case 1:
                run_materialized();
                run_asmgrep();
                run_count();
                break;
            default:
                run_asmgrep();
                run_count();
                run_materialized();
                break;
            }
        }

        print_result("C++-native-count", count,
                     median(count_times), data.size());

        print_result("C++-native-materialized", count,
                     median(materialized_times), data.size());

        print_result("asmgrep-C++-API", count,
                     median(asmgrep_times), data.size());

    } catch (const std::exception &error) {
        std::cerr << "Error: " << error.what() << '\n';
        return 1;
    }

    return 0;
}
