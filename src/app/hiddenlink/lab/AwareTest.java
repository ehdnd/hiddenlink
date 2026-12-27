package app.hiddenlink.lab;

import android.annotation.SuppressLint;
import android.annotation.TargetApi;
import android.content.Context;
import android.content.pm.PackageManager;
import android.net.wifi.aware.AttachCallback;
import android.net.wifi.aware.AwarePairingConfig;
import android.net.wifi.aware.Characteristics;
import android.net.wifi.aware.DiscoverySessionCallback;
import android.net.wifi.aware.PublishConfig;
import android.net.wifi.aware.PublishDiscoverySession;
import android.net.wifi.aware.WifiAwareManager;
import android.net.wifi.aware.WifiAwareSession;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;

import java.io.IOException;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/**
 * 공유기 없이 두 기기를 잇는 Wi-Fi Aware를 이 탭이 할 수 있는지 본다.
 * 아이폰은 짝짓기까지 갖춘 상대만 받아 주므로, 짝짓기를 켠 채로 알리는 것이 되는지가 중요하다.
 */
@SuppressLint("MissingPermission") // 시험을 시작하기 전에 받는다.
final class AwareTest {
    private static final String SERVICE = "_hiddenlink._tcp";
    private static final int LOOK_SECONDS = 60;

    private final Context context;
    private final WifiAwareManager manager;
    private final Report report;

    AwareTest(Context context, Report report) {
        this.context = context;
        this.report = report;
        manager = context.getSystemService(WifiAwareManager.class);
    }

    void run() throws IOException, InterruptedException {
        report.title("Wi-Fi Aware");
        if (manager == null || !context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE)) {
            report.add("이 탭에는 Wi-Fi Aware가 없음. 이 방법은 쓸 수 없음");
            return;
        }
        if (!manager.isAvailable()) {
            throw new IOException("지금은 쓸 수 없다고 함. 와이파이와 위치를 켜고 핫스팟을 끈 다음 다시 눌러 주세요");
        }
        HandlerThread thread = new HandlerThread("aware");
        thread.start();
        Handler handler = new Handler(thread.getLooper());
        try (WifiAwareSession session = attach(handler)) {
            report.add("켜짐");
            describe(manager.getCharacteristics(), report);
            publish(session, handler, new PublishConfig.Builder().setServiceName(SERVICE)
                    .setPublishType(PublishConfig.PUBLISH_TYPE_SOLICITED).build(), "짝짓기 없이 알리기", 3);
            if (Build.VERSION.SDK_INT >= 34) {
                publish(session, handler, withPairing(), "짝짓기를 켜고 알리기", LOOK_SECONDS);
            }
        } finally {
            thread.quitSafely();
        }
    }

    static void describe(Characteristics can, Report report) {
        if (can == null) {
            report.add("Wi-Fi Aware가 있다고 하지만 정보를 주지 않음");
            return;
        }
        StringBuilder line = new StringBuilder("할 수 있는 것: 암호 " + can.getSupportedCipherSuites()
                + ", 바로 연결 " + can.isInstantCommunicationModeSupported()
                + ", 데이터 통로 " + can.getNumberOfSupportedDataPaths());
        if (Build.VERSION.SDK_INT >= 34) {
            line.append(", 짝짓기 ").append(can.isAwarePairingSupported())
                    .append(", 짝짓기 암호 ").append(can.getSupportedPairingCipherSuites());
        }
        report.add(line.toString());
    }

    @TargetApi(34)
    private static PublishConfig withPairing() {
        return new PublishConfig.Builder().setServiceName(SERVICE)
                .setPublishType(PublishConfig.PUBLISH_TYPE_SOLICITED)
                .setPairingConfig(new AwarePairingConfig.Builder()
                        .setPairingSetupEnabled(true).setPairingCacheEnabled(true).setPairingVerificationEnabled(true)
                        .setBootstrappingMethods(AwarePairingConfig.PAIRING_BOOTSTRAPPING_PIN_CODE_DISPLAY).build())
                .build();
    }

    private WifiAwareSession attach(Handler handler) throws IOException, InterruptedException {
        LinkedBlockingQueue<Object> answers = new LinkedBlockingQueue<>();
        manager.attach(new AttachCallback() {
            @Override
            public void onAttached(WifiAwareSession session) {
                answers.add(session);
            }

            @Override
            public void onAttachFailed() {
                answers.add("켜지 못함");
            }
        }, handler);
        Object answer = answers.poll(20, TimeUnit.SECONDS);
        if (answer instanceof WifiAwareSession session) {
            return session;
        }
        throw new IOException(answer == null ? "20초 동안 답이 없음" : answer.toString());
    }

    private void publish(WifiAwareSession session, Handler handler, PublishConfig config, String name, int seconds)
            throws InterruptedException {
        LinkedBlockingQueue<Object> answers = new LinkedBlockingQueue<>();
        try {
            session.publish(config, new DiscoverySessionCallback() {
                @Override
                public void onPublishStarted(PublishDiscoverySession started) {
                    answers.add(started);
                }

                @Override
                public void onSessionConfigFailed() {
                    answers.add("거절됨");
                }

                @Override
                public void onSessionTerminated() {
                    report.add(name + ": 끝남");
                }
            }, handler);
        } catch (RuntimeException e) {
            report.add(name + ": 안 됨, " + e.getMessage());
            return;
        }
        Object answer = answers.poll(20, TimeUnit.SECONDS);
        if (!(answer instanceof PublishDiscoverySession started)) {
            report.add(name + ": 안 됨, " + (answer == null ? "답이 없음" : answer));
            return;
        }
        report.add(name + ": 됨");
        if (seconds > 10) {
            report.add("지금부터 " + seconds + "초 동안 다른 기기의 와이파이 목록을 봐 주세요. 이름 없는 네트워크가 새로 생기나요?");
        }
        Thread.sleep(seconds * 1000L);
        started.close();
    }
}
