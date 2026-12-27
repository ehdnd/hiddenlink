package app.hiddenlink.lab;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

/**
 * 아이폰 → 탭 쪽이 왜 느리고 무엇이 빠른지 잰다. 아이폰에게 꾸러미의 크기, 급한 정도, 받는 쪽을 바꿔 가며 보내게 하고 언제 몇
 * 개가 닿는지 본다.
 */
final class SpeedTest {
    private static final int FULL = 1200;
    private static final int SOME = 60;
    private static final int MANY = 2_000;

    /** 아이폰이 보내는 방법: 소켓, 받는 곳을 먼저 정한 소켓, Network 프레임워크. 막는 규칙이 서로 다를 수 있다. */
    private static final String[] WAYS = {"socket", "connected", "network"};
    /** 아이폰의 SO_NET_SERVICE_TYPE. 급할수록 전파를 잡으려고 기다리는 시간이 짧다. */
    private static final Map<Integer, String> SERVICES = new LinkedHashMap<>();

    static {
        SERVICES.put(1, "뒷일");
        SERVICES.put(8, "빠른 답");
        SERVICES.put(6, "스트리밍");
        SERVICES.put(5, "실시간 영상");
        SERVICES.put(3, "화상 통화");
        SERVICES.put(4, "통화");
        SERVICES.put(2, "신호");
        SERVICES.put(7, "관리");
    }

    private final Phone phone;
    private final Link link;
    private final Report report;
    private final Burst burst;
    private int lastTag;
    /** 탭에게만 보낸 것이 닿은 방법. */
    private String alone = WAYS[0];
    /** 모두에게 보낸 것이 닿은 주소와 방법. 닿은 것이 없으면 null */
    private String[] everyone;

    SpeedTest(Phone phone, Link link, Report report, Burst burst) {
        this.phone = phone;
        this.link = link;
        this.report = report;
        this.burst = burst;
    }

    void full() throws IOException, InterruptedException {
        JSONObject before = look();
        report.add("왕복 " + list(phone.meter.times(30)) + "ms");
        for (String way : WAYS) {
            Burst.Result small = burst.run(phone, "탭에게만 " + way, null, 0, 100, SOME, way);
            tell(small);
            if (small.arrived() > 0) {
                alone = way;
                break;
            }
        }
        tell(toTablet("탭에게만", 0, 500));
        tell(toTablet("탭에게만", 0, FULL));
        int best = services();
        everybody();
        report.add("연결 하나로 받기: " + Meter.speed(phone.meter.receive(4_000)));
        if (best != 0) {
            report.add("연결 하나로 받기(" + SERVICES.get(best) + "): " + Meter.speed(together(1, best, 4_000)));
        }
        report.add("연결 네 개로 함께 받기: " + Meter.speed(together(4, 0, 4_000)));
        report.add("탭 → 아이폰: " + Meter.speed(phone.meter.send(2_000)));
        bothWays();
        compare(before, look());
    }

    /** 이어져 있는 동안 가끔 재는 것. */
    String brief() throws IOException, InterruptedException {
        double[] times = phone.meter.times(10);
        Burst.Result one = toTablet("", 0, FULL);
        String line = String.format(Locale.ROOT, "왕복 %.0fms(~%.0f), 탭에게만 %s(%d/%d)", times[5], times[9],
                Meter.speed(one.bitsPerSecond() / 8), one.arrived(), one.sent());
        if (everyone != null) {
            Burst.Result all = burst.run(phone, "", everyone[0], 0, FULL, 300, everyone[1]);
            line += String.format(Locale.ROOT, ", 모두에게 %s(%d/%d)", Meter.speed(all.bitsPerSecond() / 8), all.arrived(), all.sent());
        }
        return line + ", 연결로 " + Meter.speed(phone.meter.receive(2_000));
    }

    void learnFrom(SpeedTest earlier) {
        alone = earlier.alone;
        everyone = earlier.everyone;
    }

    private Burst.Result toTablet(String name, int service, int size) throws IOException, InterruptedException {
        return burst.run(phone, name, null, service, size, SOME, alone);
    }

    private void tell(Burst.Result result) {
        report.add(result.line());
    }

    /** @return 보통보다 뚜렷이 빠른 것이 있으면 그 번호, 없으면 0 */
    private int services() throws IOException, InterruptedException {
        double usual = toTablet("", 0, FULL).bitsPerSecond();
        int best = 0;
        double most = usual * 1.3;
        for (Map.Entry<Integer, String> service : SERVICES.entrySet()) {
            Burst.Result result = toTablet("탭에게만, " + service.getValue(), service.getKey(), FULL);
            tell(result);
            if (result.bitsPerSecond() > most && result.arrived() > SOME / 2) {
                most = result.bitsPerSecond();
                best = service.getKey();
            }
        }
        return best;
    }

    /** 모두에게 보낸 것은 받았다는 신호를 기다리지 않는다. 아이폰이 앱에게 허락한다면 이쪽이 훨씬 빠를 수 있다. */
    private void everybody() throws IOException, InterruptedException {
        for (String way : WAYS) {
            for (String group : Burst.GROUPS) {
                Burst.Result result = burst.run(phone, "모두에게 " + group + " " + way, group, 0, FULL, SOME, way);
                tell(result);
                if (everyone == null && result.arrived() > SOME / 4) {
                    everyone = new String[] {group, way};
                }
            }
            if (everyone != null) {
                break;
            }
        }
        if (everyone == null) {
            return;
        }
        for (int service : new int[] {0, 3, 4}) {
            tell(burst.run(phone, "모두에게 많이, " + SERVICES.getOrDefault(service, "보통"), everyone[0], service, FULL, MANY, everyone[1]));
        }
        tell(burst.run(phone, "모두에게 작은 것", everyone[0], 0, 100, SOME, everyone[1]));
    }

    /** 아이폰에게 연결을 몇 개 더 걸게 해서 한꺼번에 받는다. 초당 바이트를 돌려준다. */
    private double together(int count, int service, long ms) throws IOException, InterruptedException {
        List<Phone> more = dial(count, service);
        ExecutorService workers = Executors.newFixedThreadPool(count);
        try {
            List<Callable<Double>> works = new ArrayList<>();
            more.forEach(one -> works.add(() -> one.meter.receive(ms)));
            double sum = 0;
            for (Future<Double> rate : workers.invokeAll(works)) {
                sum += rate.get();
            }
            return sum;
        } catch (ExecutionException e) {
            throw new IOException("함께 받다 끊김: " + e.getCause().getMessage(), e);
        } finally {
            workers.shutdownNow();
            more.forEach(Phone::close);
        }
    }

    /** 탭이 마구 보내는 동안에도 아이폰이 보낸 것이 닿는지. */
    private void bothWays() throws IOException, InterruptedException {
        Phone other = dial(1, 0).get(0);
        ExecutorService worker = Executors.newSingleThreadExecutor();
        try {
            Future<Double> sending = worker.submit(() -> other.meter.send(6_000));
            Thread.sleep(500);
            tell(toTablet("보내면서 탭에게만", 0, FULL));
            if (everyone != null) {
                tell(burst.run(phone, "보내면서 모두에게", everyone[0], 0, FULL, 500, everyone[1]));
            }
            report.add("그동안 탭 → 아이폰: " + Meter.speed(sending.get()));
        } catch (ExecutionException e) {
            throw new IOException("보내다 끊김: " + e.getCause().getMessage(), e);
        } finally {
            worker.shutdownNow();
            other.close();
        }
    }

    private List<Phone> dial(int count, int service) throws IOException, InterruptedException {
        lastTag++;
        try {
            phone.ask(new JSONObject().put("do", "dial").put("tag", lastTag).put("count", count).put("service", service), 5_000);
        } catch (JSONException e) {
            throw new AssertionError(e);
        }
        List<Phone> more = link.extras(lastTag, count, 10_000);
        if (more.size() < count) {
            more.forEach(Phone::close);
            throw new IOException("연결 " + count + "개를 더 걸어 달라고 했으나 " + more.size() + "개만 옴");
        }
        return more;
    }

    /** 아이폰의 무선 통로가 지금까지 센 꾸러미. */
    private JSONObject look() throws IOException {
        try {
            return phone.ask(new JSONObject().put("do", "look"), 5_000);
        } catch (JSONException e) {
            throw new AssertionError(e);
        }
    }

    private void compare(JSONObject before, JSONObject after) {
        Map<String, JSONObject> old = new HashMap<>();
        each(before, one -> old.put(one.optString("name"), one));
        each(after, one -> {
            List<String> changes = new ArrayList<>();
            JSONObject earlier = old.get(one.optString("name"));
            one.keys().forEachRemaining(key -> {
                long change = one.optLong(key) - (earlier == null ? 0 : earlier.optLong(key));
                if (!key.equals("name") && !key.equals("mtu") && change != 0) {
                    changes.add(key + " +" + change);
                }
            });
            if (!changes.isEmpty()) {
                report.add("아이폰의 " + one.optString("name") + "(한 번에 " + one.optInt("mtu") + "바이트)가 센 것: " + String.join(", ", changes));
            }
        });
    }

    private interface Visitor {
        void visit(JSONObject one);
    }

    private static void each(JSONObject answer, Visitor visitor) {
        JSONArray all = answer.optJSONArray("interfaces");
        for (int i = 0; all != null && i < all.length(); i++) {
            visitor.visit(all.optJSONObject(i));
        }
    }

    private static String list(double[] times) {
        StringBuilder text = new StringBuilder();
        for (double time : times) {
            text.append(text.length() == 0 ? "" : " ").append(String.format(Locale.ROOT, time < 10 ? "%.1f" : "%.0f", time));
        }
        return text.toString();
    }
}
