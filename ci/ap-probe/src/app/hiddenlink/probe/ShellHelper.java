package app.hiddenlink.probe;

import android.content.AttributionSource;
import android.content.Context;
import android.content.ContextWrapper;
import android.net.wifi.SoftApConfiguration;
import android.net.wifi.WifiManager;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.Process;

import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.util.concurrent.Executor;
import java.util.function.Supplier;

/**
 * adb 셸(uid 2000, 루트 아님)로 실행해 이름을 숨긴 AP를 켤 수 있는지 확인한다.
 * CLASSPATH=<apk> app_process / app.hiddenlink.probe.ShellHelper lohs|tether 1|2
 */
public final class ShellHelper {
    private static final String SHELL = "com.android.shell";
    private static Object keep; // 예약을 놓으면 시스템이 AP를 끈다.

    public static void main(String[] args) throws Exception {
        Looper.prepareMainLooper();
        System.out.println("BEGIN uid=" + Process.myUid() + " route=" + args[0] + " band=" + args[1]);
        Context context = new ShellContext(systemContext());
        SoftApConfiguration config = ProbeActivity.buildConfig(Integer.parseInt(args[1]), true);
        try {
            if (args[0].equals("lohs")) {
                startLocalOnly(context, config);
            } else {
                startTethering(context, config);
            }
            System.out.println("CALLED");
        } catch (InvocationTargetException e) {
            System.out.println("REFUSED " + e.getCause());
        }
        new Handler(Looper.getMainLooper()).postDelayed(() -> System.exit(0), 8_000);
        Looper.loop();
    }

    private static void startLocalOnly(Context context, SoftApConfiguration config) throws Exception {
        Class<?> service = Class.forName("android.net.wifi.IWifiManager");
        Object remote = Class.forName("android.net.wifi.IWifiManager$Stub")
                .getMethod("asInterface", IBinder.class).invoke(null, binder("wifi"));
        WifiManager wifi = (WifiManager) WifiManager.class
                .getConstructor(Context.class, service, Looper.class)
                .newInstance(context, remote, Looper.getMainLooper());
        WifiManager.class.getMethod("startLocalOnlyHotspot", SoftApConfiguration.class, Executor.class,
                WifiManager.LocalOnlyHotspotCallback.class).invoke(wifi, config, context.getMainExecutor(),
                new WifiManager.LocalOnlyHotspotCallback() {
                    @Override
                    public void onStarted(WifiManager.LocalOnlyHotspotReservation started) {
                        keep = started;
                        SoftApConfiguration running = started.getSoftApConfiguration();
                        System.out.println("STARTED hidden=" + running.isHiddenSsid()
                                + " ssid=" + running.getWifiSsid());
                    }

                    @Override
                    public void onFailed(int reason) {
                        System.out.println("FAILED reason=" + reason);
                    }
                });
    }

    private static void startTethering(Context context, SoftApConfiguration config) throws Exception {
        Class<?> manager = Class.forName("android.net.TetheringManager");
        Class<?> builderType = Class.forName("android.net.TetheringManager$TetheringRequest$Builder");
        Object builder = builderType.getConstructor(int.class).newInstance(0); // TETHERING_WIFI
        builderType.getMethod("setSoftApConfiguration", SoftApConfiguration.class).invoke(builder, config);
        builderType.getMethod("setExemptFromEntitlementCheck", boolean.class).invoke(builder, true);
        builderType.getMethod("setShouldShowEntitlementUi", boolean.class).invoke(builder, false);
        Object request = builderType.getMethod("build").invoke(builder);
        Class<?> callback = Class.forName("android.net.TetheringManager$StartTetheringCallback");
        Object listener = Proxy.newProxyInstance(callback.getClassLoader(), new Class<?>[]{callback},
                (proxy, method, values) -> {
                    System.out.println("TETHER " + method.getName()
                            + (values == null ? "" : " " + values[0]));
                    return null;
                });
        Constructor<?> constructor = manager.getConstructor(Context.class, Supplier.class);
        Object tethering = constructor.newInstance(context, (Supplier<IBinder>) () -> binder("tethering"));
        keep = tethering;
        for (Method method : manager.getMethods()) {
            Class<?>[] types = method.getParameterTypes();
            if (method.getName().equals("startTethering") && types.length == 3
                    && types[0].getSimpleName().equals("TetheringRequest")) {
                method.invoke(tethering, request, context.getMainExecutor(), listener);
                return;
            }
        }
        throw new NoSuchMethodException("startTethering");
    }

    private static IBinder binder(String name) {
        try {
            return (IBinder) Class.forName("android.os.ServiceManager")
                    .getMethod("getService", String.class).invoke(null, name);
        } catch (ReflectiveOperationException e) {
            throw new IllegalStateException(e);
        }
    }

    private static Context systemContext() throws ReflectiveOperationException {
        Class<?> type = Class.forName("android.app.ActivityThread");
        Constructor<?> constructor = type.getDeclaredConstructor();
        constructor.setAccessible(true);
        Object thread = constructor.newInstance();
        Field current = type.getDeclaredField("sCurrentActivityThread");
        current.setAccessible(true);
        current.set(null, thread);
        Field system = type.getDeclaredField("mSystemThread");
        system.setAccessible(true);
        system.setBoolean(thread, true);
        return (Context) type.getMethod("getSystemContext").invoke(thread);
    }

    /** 시스템 서비스가 호출자를 셸 패키지로 알아보게 한다. */
    private static final class ShellContext extends ContextWrapper {
        ShellContext(Context base) {
            super(base);
        }

        @Override
        public String getPackageName() {
            return SHELL;
        }

        public String getOpPackageName() {
            return SHELL;
        }

        @Override
        public Context getApplicationContext() {
            return this;
        }

        @Override
        public AttributionSource getAttributionSource() {
            return new AttributionSource.Builder(Process.myUid()).setPackageName(SHELL).build();
        }
    }
}
