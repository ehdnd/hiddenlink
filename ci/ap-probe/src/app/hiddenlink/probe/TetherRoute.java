package app.hiddenlink.probe;

import android.content.Context;
import android.net.wifi.SoftApConfiguration;
import android.util.Log;

import java.lang.reflect.InvocationHandler;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.util.Arrays;
import java.util.concurrent.Executor;

/** 안드로이드 16에서 공개된 TetheringManager 로 정해진 설정의 AP를 켠다. 일반 앱은 거절되어야 한다. */
final class TetherRoute {
    private static final String MANAGER = "android.net.TetheringManager";
    private static final int TETHERING_WIFI = 0;

    static void start(Context context, SoftApConfiguration config) throws ReflectiveOperationException {
        Class<?> type = Class.forName(MANAGER + "$TetheringRequest$Builder");
        Object builder = type.getConstructor(int.class).newInstance(TETHERING_WIFI);
        type.getMethod("setSoftApConfiguration", SoftApConfiguration.class).invoke(builder, config);
        call(context, "startTethering", type.getMethod("build").invoke(builder), "StartTetheringCallback");
    }

    private static void call(Context context, String name, Object request, String callback)
            throws ReflectiveOperationException {
        Class<?> listenerType = Class.forName(MANAGER + "$" + callback);
        InvocationHandler log = (proxy, method, values) -> {
            Log.i("HLPROBE", method.getName().equals("onTetheringStarted")
                    ? "STARTED tethering" : "FAILED " + method.getName() + Arrays.toString(values));
            return null;
        };
        Object listener = Proxy.newProxyInstance(listenerType.getClassLoader(), new Class<?>[]{listenerType}, log);
        Method method = Class.forName(MANAGER)
                .getMethod(name, request.getClass(), Executor.class, listenerType);
        method.invoke(context.getSystemService("tethering"), request, context.getMainExecutor(), listener);
    }
}
