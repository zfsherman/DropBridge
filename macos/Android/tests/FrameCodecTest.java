import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Base64;

/** Host-only tests. No adb, clipboard, log payloads, timers or test framework. */
public final class FrameCodecTest {
    private static final String ID = "01234567-89AB-CDEF-0123-456789ABCDEF";
    private static final String OTHER = "89ABCDEF-0123-4567-89AB-CDEF01234567";
    private static final String FIRST = "SET " + ID + " 1 ";
    private static final String READY = "READY 1\nSTATE UNLOCKED\n";
    private static int checks;

    private static final class Phone implements ClipboardAgent.Device {
        boolean unlocked = true;
        boolean lockAfterWrite, replaceLabel, replaceText, deny;
        String label, text;
        int writes, reads;

        @Override public boolean unlocked() { return unlocked; }

        @Override public boolean writeIfUnlocked(String newLabel, String newText) {
            if (!unlocked) return false;
            if (deny) throw new SecurityException(newText);
            check(!newLabel.equals(label));
            writes++;
            label = replaceLabel ? "other" : newLabel;
            text = replaceText ? "other" : newText;
            if (lockAfterWrite) unlocked = false;
            return true;
        }

        @Override public CharSequence readIfLabeled(String expected) {
            reads++;
            return expected.equals(label) ? text : null;
        }
    }

    private final Phone phone = new Phone();
    private final ByteArrayOutputStream output = new ByteArrayOutputStream();
    private final ClipboardAgent agent;

    private FrameCodecTest(boolean unlocked) throws IOException {
        phone.unlocked = unlocked;
        agent = new ClipboardAgent(phone, output);
        agent.start(0);
    }

    private static void check(boolean value) {
        checks++;
        if (!value) throw new AssertionError("check " + checks);
    }

    private static String encode(String text) {
        return Base64.getEncoder().encodeToString(text.getBytes(StandardCharsets.UTF_8));
    }

    private boolean input(String line) throws IOException {
        byte[] bytes = line.getBytes(StandardCharsets.UTF_8);
        return agent.receive(bytes, bytes.length);
    }

    private void expect(String lines) {
        check(output.toString(StandardCharsets.US_ASCII).equals(lines));
        output.reset();
    }

    private static void heartbeatAndQuit() throws IOException {
        FrameCodecTest t = new FrameCodecTest(false);
        t.expect("READY 1\nSTATE LOCKED\n");
        check(t.input(FIRST + "YQ==\n"));
        t.expect("ACK " + ID + " 1 LOCKED\n");
        check(t.phone.writes == 0 && t.phone.reads == 0);
        t.phone.unlocked = true;
        t.agent.tick(200);
        t.expect("STATE UNLOCKED\n");
        String set = "SET " + ID + " 3 ";
        check(t.input(set));
        t.agent.tick(1199);
        t.expect("");
        t.agent.tick(1200);
        t.expect("STATE UNLOCKED\n");
        check(t.input("YQ==\n"));
        t.expect("ACK " + ID + " 3 OK\n");
        t.phone.unlocked = false;
        t.agent.tick(1300);
        t.expect("STATE LOCKED\n");
        check(!t.input("QUIT\n" + set + "YQ==\n"));
        t.expect("");
        check(t.phone.writes == 1 && t.phone.reads == 1);
    }

    private static void roundTrips() throws IOException {
        FrameCodecTest t = new FrameCodecTest(true);
        t.expect(READY);
        String[] samples = {"  中文 \t\r\n👨‍👩‍👧‍👦 e\u0301\n ", "  ", "https://example.org/?s=+&a=1",
                "文".repeat(2138) + "ab", "🟢".repeat(16384)};
        int seq = 0;
        for (String sample : samples) {
            seq += 2;
            String line = "SET " + ID + " " + seq + " " + encode(sample) + "\n";
            for (int start = 0; start < line.length(); start += 317) {
                check(t.input(line.substring(start, Math.min(start + 317, line.length()))));
            }
            check(sample.equals(t.phone.text));
            t.expect("ACK " + ID + " " + seq + " OK\n");
        }
        String high = "9223372036854775808", max = "18446744073709551615";
        check(t.input("SET " + ID + " " + high + " YQ==\nSET " + ID + " " + max + " Yg==\n"));
        t.expect("ACK " + ID + " " + high + " OK\nACK " + ID + " " + max + " OK\n");
        check("b".equals(t.phone.text));
    }

    private static void writeFailures() throws IOException {
        FrameCodecTest t = new FrameCodecTest(true);
        t.expect(READY);
        String payload = encode("synthetic-only") + "\n";
        t.phone.unlocked = false; // Locked between last heartbeat and setPrimaryClip.
        check(t.input(FIRST + payload));
        t.expect("ACK " + ID + " 1 LOCKED\n");
        check(t.phone.writes == 0 && t.phone.reads == 0);
        t.phone.unlocked = true;
        t.phone.lockAfterWrite = true;
        check(t.input("SET " + ID + " 2 " + payload));
        t.expect("ACK " + ID + " 2 LOCKED\n");
        check(t.phone.writes == 1 && t.phone.reads == 0);
        t.phone.unlocked = true;
        t.phone.lockAfterWrite = false;
        t.phone.replaceLabel = true;
        check(t.input("SET " + ID + " 3 " + payload));
        t.phone.replaceLabel = false;
        t.phone.replaceText = true;
        check(t.input("SET " + ID + " 4 " + payload));
        t.phone.deny = true;
        check(t.input("SET " + ID + " 5 " + payload));
        t.expect("ACK " + ID + " 3 ERROR\nACK " + ID + " 4 ERROR\nACK " + ID + " 5 ERROR\n");
        check(t.phone.writes == 3 && t.phone.reads == 2);
    }

    private static void lockDuringPartialFrame() throws IOException {
        FrameCodecTest t = new FrameCodecTest(true);
        check(t.input(FIRST + "YQ"));
        t.phone.unlocked = false;
        t.agent.tick(200);
        t.phone.unlocked = true;
        t.agent.tick(400);
        check(t.input("==\n"));
        t.expect(READY + "STATE LOCKED\nSTATE UNLOCKED\nACK " + ID + " 1 LOCKED\n");
        check(t.phone.writes == 0 && t.phone.reads == 0);
        check(t.input("SET " + ID + " 2 Yg==\n"));
        t.expect("ACK " + ID + " 2 OK\n");
        check(t.phone.writes == 1 && "b".equals(t.phone.text));
    }

    private static void rejectReplay() throws IOException {
        for (String key : new String[]{ID + " 5", ID + " 3", OTHER + " 6"}) {
            FrameCodecTest t = new FrameCodecTest(true);
            check(t.input("SET " + ID + " 5 YQ==\n"));
            check(!t.input("SET " + key + " Yg==\n"));
            t.expect(READY + "ACK " + ID + " 5 OK\nACK " + key + " ERROR\n");
            check(t.phone.writes == 1 && "a".equals(t.phone.text));
        }
    }

    private static void malformedFrames() throws IOException {
        String[] bad = {"", "GET", "QUIT ", "SET", FIRST, FIRST + "YQ", FIRST + "YQ== ",
                FIRST + "YR==", FIRST + "____", FIRST + "/w==", FIRST + "7aCA",
                FIRST + "YQ==\r", FIRST + "\0", FIRST + "文", FIRST + " YQ==",
                "SET " + ID.toLowerCase(java.util.Locale.ROOT) + " 1 YQ==", "SET A 1 YQ==",
                "SET " + ID + " 0 YQ==", "SET " + ID + " +1 YQ==", "SET " + ID + " -1 YQ==",
                "SET " + ID + " 01 YQ==", "SET " + ID + " 18446744073709551616 YQ==",
                FIRST + encode("a".repeat(65537))};
        for (String line : bad) {
            FrameCodecTest t = new FrameCodecTest(true);
            try {
                t.input(line + "\n" + FIRST + "YQ==\n");
                throw new AssertionError("malformed input accepted");
            } catch (IOException expected) {
                check(t.phone.writes == 0 && t.phone.reads == 0);
                t.expect(READY);
            }
        }
        FrameCodecTest t = new FrameCodecTest(true);
        check(t.input("A".repeat(90 * 1024 - 1)));
        try {
            t.input("A"); // Reject at the limit even if no LF ever arrives.
            throw new AssertionError("oversized partial frame accepted");
        } catch (IOException expected) {
            check(t.phone.writes == 0);
            t.expect(READY);
        }
    }

    private static void prepareSharedMemoryTolerance() throws Exception {
        // Host JVM lacks com.android.internal.os.ApplicationSharedMemory (same as Android API 29-35).
        ShellContext.prepareSharedMemory();
        check(true);
    }

    public static void main(String[] args) throws Exception {
        heartbeatAndQuit();
        roundTrips();
        writeFailures();
        lockDuringPartialFrame();
        rejectReplay();
        malformedFrames();
        prepareSharedMemoryTolerance();
        System.out.println("FrameCodecTest passed (" + checks + " checks)");
    }
}
