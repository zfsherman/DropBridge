import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Base64;
import java.util.regex.Pattern;

/** One bounded ASCII stream per app_process. No payload in protocol errors. */
final class FrameCodec {
    static final int MAX_FRAME = 90 * 1024;
    static final int MAX_TEXT = 64 * 1024;
    private static final Pattern UUID = Pattern.compile(
            "[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}");
    private static final Pattern SEQUENCE = Pattern.compile("[1-9][0-9]{0,19}");

    enum Result { OK, LOCKED, ERROR }

    static final class Frame {
        final String session;
        final long sequence;
        final String text;

        Frame(String session, long sequence, String text) {
            this.session = session;
            this.sequence = sequence;
            this.text = text;
        }

        String ack(Result result) {
            return "ACK " + session + " " + Long.toUnsignedString(sequence) + " " + result.name();
        }
    }

    private final byte[] buffer = new byte[MAX_FRAME];
    private int length;
    private String session;
    private long lastSequence;

    boolean hasPartialFrame() {
        return length != 0;
    }

    // Keep partial frames across poll timeouts. Reserve the final byte for LF.
    String append(byte value) throws IOException {
        if (value == '\n') {
            String line = new String(buffer, 0, length, StandardCharsets.US_ASCII);
            Arrays.fill(buffer, 0, length, (byte) 0);
            length = 0;
            return line;
        }
        if (value < 0x20 || value > 0x7e || length >= MAX_FRAME - 1) throw new IOException();
        buffer[length++] = value;
        return null;
    }

    Frame decode(String line) throws IOException {
        String[] parts = line.split(" ", 4);
        if (parts.length != 4 || !"SET".equals(parts[0])
                || !UUID.matcher(parts[1]).matches() || !SEQUENCE.matcher(parts[2]).matches()) {
            throw new IOException();
        }
        try {
            long sequence = Long.parseUnsignedLong(parts[2]);
            byte[] bytes = Base64.getDecoder().decode(parts[3]);
            if (bytes.length == 0 || bytes.length > MAX_TEXT
                    || !Base64.getEncoder().encodeToString(bytes).equals(parts[3])) {
                throw new IOException();
            }
            String text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString();
            return new Frame(parts[1], sequence, text);
        } catch (IllegalArgumentException invalid) {
            throw new IOException();
        }
    }

    // Consume the sequence even on LOCKED/ERROR. A lost acknowledgement is never replayed.
    boolean accept(Frame frame) {
        if (session != null && !session.equals(frame.session)) return false;
        if (Long.compareUnsigned(frame.sequence, lastSequence) <= 0) return false;
        session = frame.session;
        lastSequence = frame.sequence;
        return true;
    }
}
