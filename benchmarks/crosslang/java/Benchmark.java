
import com.asmgrep.Asmgrep;
import com.asmgrep.Match;

import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

public final class Benchmark {
    private static volatile long benchmarkSink;

    private static final class NativeMatch {
        final long lineNumber;
        final byte[] text;

        NativeMatch(long lineNumber, byte[] text) {
            this.lineNumber = lineNumber;
            this.text = text;
        }
    }

    private static boolean contains(
            byte[] data, int start, int end, byte[] pattern) {

        if (pattern.length == 0) {
            return true;
        }

        int last = end - pattern.length;

        for (int i = start; i <= last; i++) {
            if (data[i] != pattern[0]) {
                continue;
            }

            int j = 1;

            while (j < pattern.length && data[i + j] == pattern[j]) {
                j++;
            }

            if (j == pattern.length) {
                return true;
            }
        }

        return false;
    }

    private static long nativeCount(byte[] data, byte[] pattern) {
        long matches = 0;
        int cursor = 0;

        while (cursor < data.length) {
            int end = cursor;

            while (end < data.length && data[end] != '\n') {
                end++;
            }

            if (contains(data, cursor, end, pattern)) {
                matches++;
            }

            if (end == data.length) {
                break;
            }

            cursor = end + 1;
        }

        return matches;
    }

    private static List<NativeMatch> nativeMaterialized(
            byte[] data, byte[] pattern) {

        List<NativeMatch> matches = new ArrayList<>();
        int cursor = 0;
        long lineNumber = 1;

        while (cursor < data.length) {
            int end = cursor;

            while (end < data.length && data[end] != '\n') {
                end++;
            }

            if (contains(data, cursor, end, pattern)) {
                matches.add(new NativeMatch(
                        lineNumber,
                        Arrays.copyOfRange(data, cursor, end)));
            }

            if (end == data.length) {
                break;
            }

            cursor = end + 1;
            lineNumber++;
        }

        return matches;
    }

    private static List<Match> asmgrepSearch(
            byte[] data, byte[] pattern) {
        return Asmgrep.searchBytes(pattern, data);
    }

    private interface Search {
        long run();
    }

private static long checksumNative(List<NativeMatch> matches) {
    long checksum = matches.size();

    for (NativeMatch match : matches) {
        checksum = checksum * 31 + match.lineNumber;
    }

    return checksum;
}

private static long checksumAsmgrep(List<Match> matches) {
    long checksum = matches.size();

    for (Match match : matches) {
        checksum = checksum * 31 + match.getLineNumber();
    }

    return checksum;
}

    private static double measureMs(Search search) {
        long start = System.nanoTime();
        long result = search.run();
        long end = System.nanoTime();

        benchmarkSink = result;
        return (end - start) / 1_000_000.0;
    }

    private static double median(List<Double> values) {
        Collections.sort(values);
        int middle = values.size() / 2;

        if (values.size() % 2 == 0) {
            return (values.get(middle - 1) + values.get(middle)) / 2.0;
        }

        return values.get(middle);
    }

    private static void printResult(
            String name, long matches, double milliseconds, int bytes) {

        double mib = bytes / (1024.0 * 1024.0);
        double throughput = milliseconds > 0
                ? mib / (milliseconds / 1000.0)
                : 0;

        System.out.printf(
                "%-26s matches=%d median=%.3f ms throughput=%.2f MiB/s%n",
                name, matches, milliseconds, throughput);
    }

    private static void verify(
            List<NativeMatch> nativeMatches,
            List<Match> asmgrepMatches) {

        if (nativeMatches.size() != asmgrepMatches.size()) {
            throw new AssertionError("Match count mismatch");
        }

        for (int i = 0; i < nativeMatches.size(); i++) {
            NativeMatch nativeMatch = nativeMatches.get(i);
            Match asmgrepMatch = asmgrepMatches.get(i);

            if (nativeMatch.lineNumber != asmgrepMatch.getLineNumber()) {
                throw new AssertionError(
                        "Line number mismatch at result " + i);
            }

            if (!Arrays.equals(nativeMatch.text, asmgrepMatch.getBytes())) {
                throw new AssertionError(
                        "Line contents mismatch at result " + i);
            }
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 2 || args.length > 3) {
            System.err.println(
                    "Usage: Benchmark <file> <pattern> [rounds]");
            System.exit(2);
        }

        String path = args[0];
        byte[] pattern = args[1].getBytes("UTF-8");
        int rounds = args.length == 3 ? Integer.parseInt(args[2]) : 7;

        if (rounds < 1 || rounds > 1000) {
            System.err.println("Rounds must be between 1 and 1000");
            System.exit(2);
        }

        byte[] data = Files.readAllBytes(Paths.get(path));

        long count = nativeCount(data, pattern);
        List<NativeMatch> nativeMatches =
                nativeMaterialized(data, pattern);
        List<Match> asmgrepMatches =
                asmgrepSearch(data, pattern);

        if (count != nativeMatches.size()) {
            throw new AssertionError("Native count/materialized mismatch");
        }

        verify(nativeMatches, asmgrepMatches);

        System.out.println("File: " + path);
        System.out.println("Bytes: " + data.length);
        System.out.println("Pattern: '" + args[1] + "' ("
                + pattern.length + " bytes)");
        System.out.println("Correctness: PASS (" + count
                + " matching lines; contents and line numbers verified)\n");

        final byte[] input = data;
        final byte[] needle = pattern;

        Search countSearch = () -> nativeCount(input, needle);

        Search materializedSearch = () ->
                checksumNative(nativeMaterialized(input, needle));

        Search asmgrepSearch = () ->
                checksumAsmgrep(asmgrepSearch(input, needle));

        // Warm up all three implementations.
        for (int i = 0; i < 5; i++) {
            benchmarkSink = countSearch.run();
            benchmarkSink = materializedSearch.run();
            benchmarkSink = asmgrepSearch.run();
        }

        List<Double> countTimes = new ArrayList<>();
        List<Double> materializedTimes = new ArrayList<>();
        List<Double> asmgrepTimes = new ArrayList<>();

        // Rotate execution order to reduce ordering bias.
        for (int i = 0; i < rounds; i++) {
            switch (i % 3) {
                case 0:
                    countTimes.add(measureMs(countSearch));
                    materializedTimes.add(measureMs(materializedSearch));
                    asmgrepTimes.add(measureMs(asmgrepSearch));
                    break;

                case 1:
                    materializedTimes.add(measureMs(materializedSearch));
                    asmgrepTimes.add(measureMs(asmgrepSearch));
                    countTimes.add(measureMs(countSearch));
                    break;

                default:
                    asmgrepTimes.add(measureMs(asmgrepSearch));
                    countTimes.add(measureMs(countSearch));
                    materializedTimes.add(measureMs(materializedSearch));
                    break;
            }
        }

        printResult("Java-native-count", count,
                median(countTimes), data.length);

        printResult("Java-native-materialized", count,
                median(materializedTimes), data.length);

        printResult("asmgrep-Java-API", count,
                median(asmgrepTimes), data.length);
    }
}
