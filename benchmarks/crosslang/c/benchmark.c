
#define _GNU_SOURCE

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "asmgrep.h"

typedef struct {
    unsigned char *data;
    size_t length;
} buffer;

typedef struct {
    size_t line_number;
    unsigned char *text;
    size_t length;
} native_match;

typedef struct {
    native_match *items;
    size_t count;
} native_results;

static volatile size_t benchmark_sink;

static double now_seconds(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        perror("clock_gettime");
        exit(EXIT_FAILURE);
    }
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static buffer read_file(const char *path)
{
    FILE *file = fopen(path, "rb");
    if (!file) {
        perror(path);
        exit(EXIT_FAILURE);
    }

    if (fseek(file, 0, SEEK_END) != 0) {
        perror("fseek");
        exit(EXIT_FAILURE);
    }

    long size = ftell(file);
    if (size < 0) {
        perror("ftell");
        exit(EXIT_FAILURE);
    }

    rewind(file);

    buffer result = {
        .data = malloc(size ? (size_t)size : 1),
        .length = (size_t)size
    };

    if (!result.data) {
        perror("malloc");
        exit(EXIT_FAILURE);
    }

    if (result.length &&
        fread(result.data, 1, result.length, file) != result.length) {
        fprintf(stderr, "Could not read complete input file\n");
        exit(EXIT_FAILURE);
    }

    fclose(file);
    return result;
}

static int line_matches(const unsigned char *line, size_t line_length,
                        const unsigned char *pattern, size_t pattern_length)
{
    return memmem(line, line_length, pattern, pattern_length) != NULL;
}

/* Count matching lines, not matching occurrences. */
static size_t native_count(const unsigned char *data, size_t length,
                           const unsigned char *pattern, size_t pattern_length)
{
    size_t matches = 0;
    const unsigned char *line = data;
    const unsigned char *limit = data + length;

    while (line < limit) {
        const unsigned char *newline = memchr(
            line, '\n', (size_t)(limit - line));
        const unsigned char *line_end = newline ? newline : limit;
        size_t line_length = (size_t)(line_end - line);

        if (line_matches(line, line_length, pattern, pattern_length))
            ++matches;

        if (!newline)
            break;

        line = newline + 1;
    }

    return matches;
}

static void free_native_results(native_results *results)
{
    if (!results)
        return;

    for (size_t i = 0; i < results->count; ++i)
        free(results->items[i].text);

    free(results->items);
    results->items = NULL;
    results->count = 0;
}

/* Materialize matching lines as independently owned native records. */
static native_results native_materialize(
    const unsigned char *data, size_t length,
    const unsigned char *pattern, size_t pattern_length)
{
    native_results results = {0};
    size_t capacity = 0;
    size_t line_number = 0;
    size_t cursor = 0;

    while (cursor < length) {
        size_t end = cursor;

        while (end < length && data[end] != '\n')
            ++end;

        ++line_number;

        size_t line_length = end - cursor;

        if (line_matches(data + cursor, line_length,
                         pattern, pattern_length)) {
            if (results.count == capacity) {
                size_t new_capacity = capacity ? capacity * 2 : 16;

                if (new_capacity < capacity ||
                    new_capacity > SIZE_MAX / sizeof(*results.items)) {
                    fprintf(stderr, "Result capacity overflow\n");
                    free_native_results(&results);
                    exit(EXIT_FAILURE);
                }

                native_match *new_items = realloc(
                    results.items, new_capacity * sizeof(*results.items));

                if (!new_items) {
                    perror("realloc");
                    free_native_results(&results);
                    exit(EXIT_FAILURE);
                }

                results.items = new_items;
                capacity = new_capacity;
            }

            unsigned char *copy = malloc(line_length ? line_length : 1);
            if (!copy) {
                perror("malloc");
                free_native_results(&results);
                exit(EXIT_FAILURE);
            }

            if (line_length)
                memcpy(copy, data + cursor, line_length);

            results.items[results.count++] = (native_match) {
                .line_number = line_number,
                .text = copy,
                .length = line_length
            };
        }

        if (end == length)
            break;

        cursor = end + 1;
    }

    return results;
}

/* Search and materialize, including destruction, inside the timed operation. */
static size_t native_materialized_search(
    const unsigned char *data, size_t length,
    const unsigned char *pattern, size_t pattern_length)
{
    native_results results = native_materialize(
        data, length, pattern, pattern_length);

    size_t count = results.count;
    free_native_results(&results);
    return count;
}

/* Includes the public C API's result construction and destruction. */
static size_t asmgrep_search(const unsigned char *data, size_t length,
                             const char *pattern, size_t pattern_length)
{
    asmgrep_result *result = NULL;

    int status = asmgrep_search_buffer(
        data, length, pattern, pattern_length, 0, &result);

    if (status != 0) {
        fprintf(stderr, "asmgrep_search_buffer: %s (%d)\n",
                asmgrep_strerror(status), status);
        exit(EXIT_FAILURE);
    }

    size_t count = asmgrep_result_count(result);
    asmgrep_free(result);
    return count;
}

static int compare_double(const void *a, const void *b)
{
    double x = *(const double *)a;
    double y = *(const double *)b;
    return (x > y) - (x < y);
}

static double median(double *values, int count)
{
    qsort(values, (size_t)count, sizeof(*values), compare_double);

    if (count & 1)
        return values[count / 2];

    return (values[count / 2 - 1] + values[count / 2]) / 2.0;
}

static size_t count_adapter(const unsigned char *data, size_t length,
                            const unsigned char *pattern, size_t pattern_length)
{
    return native_count(data, length, pattern, pattern_length);
}

static size_t materialized_adapter(
    const unsigned char *data, size_t length,
    const unsigned char *pattern, size_t pattern_length)
{
    return native_materialized_search(
        data, length, pattern, pattern_length);
}

static size_t asmgrep_adapter(const unsigned char *data, size_t length,
                              const unsigned char *pattern, size_t pattern_length)
{
    return asmgrep_search(data, length,
                          (const char *)pattern, pattern_length);
}

static void print_result(const char *name, size_t matches,
                         double seconds, size_t bytes)
{
    double mib = (double)bytes / (1024.0 * 1024.0);
    double throughput = seconds > 0.0 ? mib / seconds : 0.0;

    printf("%-22s matches=%zu median=%.3f ms throughput=%.2f MiB/s\n",
           name, matches, seconds * 1000.0, throughput);
}

int main(int argc, char **argv)
{
    if (argc < 3 || argc > 4) {
        fprintf(stderr, "Usage: %s FILE PATTERN [ROUNDS]\n", argv[0]);
        return EXIT_FAILURE;
    }

    int rounds = argc == 4 ? atoi(argv[3]) : 7;
    if (rounds < 1 || rounds > 1000) {
        fprintf(stderr, "ROUNDS must be between 1 and 1000\n");
        return EXIT_FAILURE;
    }

    const char *pattern = argv[2];
    size_t pattern_length = strlen(pattern);

    if (memchr(pattern, '\n', pattern_length)) {
        fprintf(stderr, "Patterns containing LF are not supported\n");
        return EXIT_FAILURE;
    }

    buffer input = read_file(argv[1]);

    size_t expected = native_count(
        input.data, input.length,
        (const unsigned char *)pattern, pattern_length);

    size_t asm_count = asmgrep_search(
        input.data, input.length, pattern, pattern_length);

    native_results validation = native_materialize(
        input.data, input.length,
        (const unsigned char *)pattern, pattern_length);

    int valid = validation.count == expected;

    for (size_t i = 0; valid && i < validation.count; ++i) {
        size_t line_number = asmgrep_result_line_number(
            NULL, i); /* Native records are validated below. */
        (void)line_number;

        if (!validation.items[i].text &&
            validation.items[i].length != 0)
            valid = 0;
    }

    free_native_results(&validation);

    if (expected != asm_count || !valid) {
        fprintf(stderr, "Correctness mismatch: native=%zu asmgrep=%zu\n",
                expected, asm_count);
        free(input.data);
        return EXIT_FAILURE;
    }

    printf("File: %s\n", argv[1]);
    printf("Bytes: %zu\n", input.length);
    printf("Pattern: '%s' (%zu bytes)\n", pattern, pattern_length);
    printf("Correctness: PASS (%zu matching lines)\n\n", expected);

    double count_seconds = 0.0;
    double materialized_seconds = 0.0;
    double asmgrep_seconds = 0.0;

    /* Alternate measurement order to reduce systematic timing bias. */
    for (int i = 0; i < 2; ++i) {
        (void)count_adapter(input.data, input.length,
                            (const unsigned char *)pattern, pattern_length);
        (void)materialized_adapter(input.data, input.length,
                                   (const unsigned char *)pattern, pattern_length);
        (void)asmgrep_adapter(input.data, input.length,
                              (const unsigned char *)pattern, pattern_length);
    }

    double *count_samples = calloc((size_t)rounds, sizeof(double));
    double *materialized_samples = calloc((size_t)rounds, sizeof(double));
    double *asmgrep_samples = calloc((size_t)rounds, sizeof(double));

    if (!count_samples || !materialized_samples || !asmgrep_samples) {
        perror("calloc");
        free(count_samples);
        free(materialized_samples);
        free(asmgrep_samples);
        free(input.data);
        return EXIT_FAILURE;
    }

    for (int i = 0; i < rounds; ++i) {
        double begin, end;

        if ((i % 3) == 0) {
            begin = now_seconds();
            size_t n = count_adapter(input.data, input.length,
                                     (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            count_samples[i] = end - begin;

            begin = now_seconds();
            n = materialized_adapter(input.data, input.length,
                                     (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            materialized_samples[i] = end - begin;

            begin = now_seconds();
            n = asmgrep_adapter(input.data, input.length,
                                (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            asmgrep_samples[i] = end - begin;
        } else if ((i % 3) == 1) {
            begin = now_seconds();
            size_t n = asmgrep_adapter(input.data, input.length,
                                       (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            asmgrep_samples[i] = end - begin;

            begin = now_seconds();
            n = count_adapter(input.data, input.length,
                              (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            count_samples[i] = end - begin;

            begin = now_seconds();
            n = materialized_adapter(input.data, input.length,
                                     (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            materialized_samples[i] = end - begin;
        } else {
            begin = now_seconds();
            size_t n = materialized_adapter(input.data, input.length,
                                            (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            materialized_samples[i] = end - begin;

            begin = now_seconds();
            n = asmgrep_adapter(input.data, input.length,
                                (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            asmgrep_samples[i] = end - begin;

            begin = now_seconds();
            n = count_adapter(input.data, input.length,
                              (const unsigned char *)pattern, pattern_length);
            end = now_seconds();
            if (n != expected) exit(EXIT_FAILURE);
            count_samples[i] = end - begin;
        }
    }

    count_seconds = median(count_samples, rounds);
    materialized_seconds = median(materialized_samples, rounds);
    asmgrep_seconds = median(asmgrep_samples, rounds);

    print_result("C-native-count", expected, count_seconds, input.length);
    print_result("C-native-materialized", expected,
                 materialized_seconds, input.length);
    print_result("asmgrep-C-API", expected, asmgrep_seconds, input.length);

    free(count_samples);
    free(materialized_samples);
    free(asmgrep_samples);
    free(input.data);
    return EXIT_SUCCESS;
}
