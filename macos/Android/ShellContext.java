import android.app.Application;
import android.app.Instrumentation;
import android.app.KeyguardManager;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.os.Looper;
import android.os.PersistableBundle;
import android.os.PowerManager;
import android.os.Process;

import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.util.Objects;

/** Android 10+ (API 29+): isolate all app_process-specific initialization here. */
final class ShellContext implements ClipboardAgent.Device {
    private static final String SHELL = "com.android.shell";
    private final ClipboardManager clipboard;
    private final KeyguardManager keyguard;
    private final PowerManager power;

    private ShellContext(Context shell) {
        clipboard = Objects.requireNonNull(shell.getSystemService(ClipboardManager.class));
        keyguard = Objects.requireNonNull(shell.getSystemService(KeyguardManager.class));
        power = Objects.requireNonNull(shell.getSystemService(PowerManager.class));
    }

    @SuppressWarnings("deprecation") // No Activity starts the main looper for app_process.
    static ShellContext create() throws Exception {
        if (Process.myUid() != Process.SHELL_UID) throw new SecurityException();
        Looper.prepareMainLooper();
        prepareSharedMemory();

        Class<?> activityThread = Class.forName("android.app.ActivityThread");
        Object thread = activityThread.getMethod("systemMain").invoke(null);
        Context system = (Context) activityThread.getMethod("getSystemContext").invoke(thread);
        Context shell = system.createPackageContext(SHELL, 0);
        if (shell.getApplicationInfo().uid != Process.myUid()) throw new SecurityException();

        // createPackageContext inherits the system context's "android" attribution.
        // Recreate the app context from the shell package's own LoadedApk.
        Class<?> contextImpl = Class.forName("android.app.ContextImpl");
        Field packageInfo = contextImpl.getDeclaredField("mPackageInfo");
        packageInfo.setAccessible(true);
        Method createApp = contextImpl.getDeclaredMethod(
                "createAppContext", activityThread, packageInfo.getType());
        createApp.setAccessible(true);
        shell = (Context) createApp.invoke(null, thread, packageInfo.get(shell));
        if (!SHELL.equals(shell.getOpPackageName()) || shell.getApplicationInfo().uid != Process.myUid()) {
            throw new SecurityException();
        }

        Application application = Instrumentation.newApplication(Application.class, shell);
        Field initial = activityThread.getDeclaredField("mInitialApplication");
        initial.setAccessible(true);
        initial.set(thread, application);
        return new ShellContext(shell);
    }

    private static void prepareSharedMemory() throws ReflectiveOperationException {
        Class<?> memory;
        try {
            memory = Class.forName("com.android.internal.os.ApplicationSharedMemory");
        } catch (ClassNotFoundException absent) {
            return; // API 29–34 do not require application shared memory.
        }
        try {
            memory.getMethod("getInstance").invoke(null);
        } catch (InvocationTargetException failure) {
            if (!(failure.getCause() instanceof IllegalStateException)) throw failure;
            Object instance = memory.getMethod("create").invoke(null);
            memory.getMethod("setInstance", memory).invoke(null, instance);
        }
    }

    @Override public boolean unlocked() {
        return power.isInteractive() && !keyguard.isKeyguardLocked() && !keyguard.isDeviceLocked();
    }

    @Override public boolean writeIfUnlocked(String label, String text) {
        ClipData clip = ClipData.newPlainText(label, text);
        PersistableBundle extras = new PersistableBundle();
        // javac inlines the string, so API 29+ needs no runtime field lookup.
        extras.putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true);
        clip.getDescription().setExtras(extras);

        if (!unlocked()) return false;
        clipboard.setPrimaryClip(clip);
        return true;
    }

    @Override public CharSequence readIfLabeled(String label) {
        // Check metadata before requesting text, and again on the same snapshot as the item.
        if (!matches(clipboard.getPrimaryClipDescription(), label)) return null;
        ClipData current = clipboard.getPrimaryClip();
        if (current == null || current.getItemCount() != 1 || !matches(current.getDescription(), label)) {
            return null;
        }
        return current.getItemAt(0).getText();
    }

    private static boolean matches(ClipDescription description, String label) {
        return description != null && description.getLabel() != null
                && label.contentEquals(description.getLabel())
                && description.hasMimeType(ClipDescription.MIMETYPE_TEXT_PLAIN);
    }
}
