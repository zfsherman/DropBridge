import android.os.SystemClock;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;

import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.UUID;

/** Entry point for an authorized adb shell. Only the wire protocol goes to stdout. */
public final class ClipboardAgent {
    interface Device {
        boolean unlocked();
        boolean writeIfUnlocked(String label, String text);
        CharSequence readIfLabeled(String label);
    }

    private final Device device;
    private final OutputStream output;
    private final FrameCodec codec = new FrameCodec();
    private boolean unlocked;
    private boolean lockChangedDuringFrame;
    private long nextHeartbeat;

    ClipboardAgent(Device device, OutputStream output) {
        this.device = device;
        this.output = output;
        this.unlocked = device.unlocked();
    }

    public static void main(String[] args) {
        OutputStream out = new FileOutputStream(FileDescriptor.out);
        ClipboardAgent agent;
        try {
            if (args.length != 0) throw new IllegalArgumentException();
            agent = new ClipboardAgent(ShellContext.create(), out);
        } catch (Exception | LinkageError incompatible) {
            try {
                out.write("ERROR INCOMPATIBLE\n".getBytes(StandardCharsets.US_ASCII));
            } catch (IOException disconnected) {
                // No other output channel is permitted.
            }
            System.exit(1);
            return;
        }

        try {
            agent.run();
        } catch (Exception | LinkageError invalidOrDisconnected) {
            // Never emit exception messages, input frames, or clipboard contents.
            System.exit(1);
        }
        System.exit(0);
    }

    // A single poll loop serializes ACKs and state. Even a partial SET cannot stall heartbeats.
    private void run() throws Exception {
        StructPollfd stdin = new StructPollfd();
        stdin.fd = FileDescriptor.in;
        stdin.events = (short) OsConstants.POLLIN;
        StructPollfd[] descriptors = {stdin};
        byte[] chunk = new byte[8192];
        start(SystemClock.elapsedRealtime());
        while (true) {
            long untilHeartbeat = nextHeartbeat - SystemClock.elapsedRealtime();
            int timeout = (int) Math.max(0, Math.min(200, untilHeartbeat));
            if (Os.poll(descriptors, timeout) > 0) {
                int count = Os.read(stdin.fd, chunk, 0, chunk.length);
                if (count <= 0 || !receive(chunk, count)) return;
                Arrays.fill(chunk, 0, count, (byte) 0);
            }
            tick(SystemClock.elapsedRealtime());
        }
    }

    void start(long now) throws IOException {
        send("READY 1");
        report(now);
    }

    void tick(long now) throws IOException {
        boolean current = device.unlocked();
        if (current != unlocked && codec.hasPartialFrame()) lockChangedDuringFrame = true;
        if (current != unlocked || now >= nextHeartbeat) {
            unlocked = current;
            report(now);
        }
    }

    private void report(long now) throws IOException {
        send(unlocked ? "STATE UNLOCKED" : "STATE LOCKED");
        nextHeartbeat = now + 1000;
    }

    boolean receive(byte[] chunk, int count) throws IOException {
        for (int i = 0; i < count; i++) {
            String line = codec.append(chunk[i]);
            if (line == null) continue;
            if ("QUIT".equals(line)) return false;
            FrameCodec.Frame frame = codec.decode(line);
            if (!codec.accept(frame)) {
                send(frame.ack(FrameCodec.Result.ERROR));
                return false;
            }
            send(frame.ack(write(frame.text)));
            lockChangedDuringFrame = false;
        }
        return true;
    }

    private FrameCodec.Result write(String text) {
        // A fragmented SET that crossed a lock boundary is stale even after unlock.
        if (!unlocked || lockChangedDuringFrame) return FrameCodec.Result.LOCKED;
        try {
            String label = "DropBridge-" + UUID.randomUUID();
            if (!device.writeIfUnlocked(label, text) || !device.unlocked()) {
                return FrameCodec.Result.LOCKED;
            }
            CharSequence actual = device.readIfLabeled(label);
            return actual != null && text.contentEquals(actual) ? FrameCodec.Result.OK : FrameCodec.Result.ERROR;
        } catch (RuntimeException failure) {
            return FrameCodec.Result.ERROR;
        }
    }

    private void send(String line) throws IOException {
        output.write((line + "\n").getBytes(StandardCharsets.US_ASCII));
        output.flush();
    }
}
