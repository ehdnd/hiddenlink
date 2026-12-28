package app.hiddenlink.tab;

import android.content.Context;
import android.net.wifi.WifiManager;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.MulticastSocket;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.util.Collections;
import java.util.HashSet;
import java.util.Random;
import java.util.Set;
import java.util.function.Consumer;

/**
 * 에어드롭이 두 기기 사이에 여는 통로. 시스템의 다른 앱이 열고 닫으므로 이 앱은 지켜보기만 한다. 통로에서는 이 앱이 먼저 접속할 수
 * 없어서, 엔진이 기다리는 곳을 계속 알리고 아이폰이 접속해 오게 한다.
 */
final class AirLink {
    /** 통로를 여는 시스템의 앱. */
    static final String MAKER = "com.google.android.mosey";

    private static final String INTERFACE = "mosey"; // 뒤에 번호가 붙는다
    private static final long LOOK_MS = 250;
    private static final int LOOKS_PER_HELLO = 2;
    private static final int MDNS_PORT = 5353;
    private static final int MAX_PACKET = 9_000;
    private static final int PACKETS_PER_HELLO = 50; // 누가 쏟아부어도 여기까지만 듣는다
    private static final long SILENCE_MS = 10_000;
    private static final byte[] MDNS_GROUP =
            {(byte) 0xff, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, (byte) 0xfb};

    private record Place(NetworkInterface nif, Inet6Address address) {
        /** 사라졌다가 다시 생긴 통로는 번호나 주소가 다르다. */
        boolean isSameAs(Place other) {
            return other != null && nif.getIndex() == other.nif.getIndex()
                    && address.equals(other.address);
        }
    }

    private final Handler link;
    private final TrialLog log;
    private final Consumer<Boolean> onChange;
    private final WifiManager.MulticastLock multicast;
    private final Handler air; // 통로가 막히면 보내다가 멈출 수 있어 스레드를 따로 쓴다
    private boolean closed; // link 스레드에서만 쓴다

    // 아래는 모두 air 스레드에서만 쓴다.
    private final Random random = new Random();
    private Place place; // 통로가 없으면 null
    private long openedAt;
    private int looks;
    private int port; // 엔진이 기다리고 있지 않으면 0
    private MulticastSocket socket; // 알리기 시작하기 전에는 null
    private InetSocketAddress group;
    private Announcement announcement; // 알리고 있지 않으면 null
    private Long phoneHeardAt; // 아이폰 앱의 답이 들리지 않으면 null
    private final Set<String> told = new HashSet<>(); // 이 이름으로 알리는 동안 이미 적은 말

    /** @param onChange 통로가 생기면 true, 사라지면 false를 받는다. link 스레드에서 불린다. */
    AirLink(Context context, Handler link, TrialLog log, Consumer<Boolean> onChange) {
        this.link = link;
        this.log = log;
        this.onChange = onChange;
        multicast = context.getSystemService(WifiManager.class).createMulticastLock("hiddenlink");
        multicast.acquire();
        HandlerThread thread = new HandlerThread("air-link");
        thread.start();
        air = new Handler(thread.getLooper());
        air.post(this::look);
    }

    /** 엔진이 기다리는 포트가 정해졌다. 엔진이 끝났으면 0을 준다. */
    void setPort(int newPort) {
        air.post(() -> {
            withdraw();
            port = newPort;
        });
    }

    void close() {
        closed = true;
        air.removeCallbacksAndMessages(null);
        air.post(this::leave);
        air.getLooper().quitSafely(); // 바로 위의 일까지는 하고 끝난다.
        multicast.release();
    }

    private void look() {
        air.postDelayed(this::look, LOOK_MS);
        try {
            Place found = find();
            if (found == null ? place != null : !found.isSameAs(place)) {
                move(found);
            }
        } catch (SocketException e) {
            return; // 살펴보는 사이에 달라졌다. 다음에 다시 본다.
        }
        looks++;
        if (place != null && port != 0 && looks % LOOKS_PER_HELLO == 0) {
            sayHello();
        }
    }

    /** 인터페이스만 있고 아직 주소가 없으면 통로가 열리지 않은 것으로 친다. */
    private static Place find() throws SocketException {
        for (NetworkInterface nif : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            if (!nif.getName().startsWith(INTERFACE)) {
                continue;
            }
            for (InetAddress address : Collections.list(nif.getInetAddresses())) {
                if (address instanceof Inet6Address own && own.isLinkLocalAddress()) {
                    return new Place(nif, own);
                }
            }
        }
        return null;
    }

    private void move(Place found) throws SocketException {
        int mtu = found == null ? 0 : found.nif.getMTU(); // 그새 사라졌으면 예외가 난다.
        long now = SystemClock.elapsedRealtime();
        if (place != null) {
            log.add("통로가 사라짐: " + (now - openedAt) / 1_000 + "초 동안 있었음");
            leave();
            report(false);
        }
        if (found != null) {
            log.add((looks == 0 ? "통로가 이미 있음: " : "통로가 생김: ")
                    + found.nif.getName() + ", MTU " + mtu);
            place = found;
            openedAt = now;
            report(true);
        }
    }

    private void report(boolean isOpen) {
        link.post(() -> {
            if (!closed) {
                onChange.accept(isOpen);
            }
        });
    }

    private void sayHello() {
        try {
            if (socket == null) {
                open();
            }
            if (announcement == null) {
                // 아이폰은 이미 아는 이름이 다시 나타나면 알아채지 못한다. 통로나 포트가 바뀌면 이름도 새로 짓는다.
                announcement = new Announcement("tab" + Integer.toHexString(random.nextInt()),
                        place.address.getAddress(), port);
            }
            send(Announcement.question());
            send(announcement.hello());
            tell("탭을 알리기 시작함: 포트 " + port);
            listenForPhone();
        } catch (IOException e) {
            closeSocket(); // 통로가 막 열렸거나 닫히는 중이다. 다음에 다시 연다.
            tell("탭을 알리지 못함: " + e.getMessage());
        }
    }

    private void open() throws IOException {
        group = new InetSocketAddress(
                Inet6Address.getByAddress(null, MDNS_GROUP, place.nif.getIndex()), MDNS_PORT);
        socket = new MulticastSocket(null);
        socket.setReuseAddress(true);
        socket.bind(new InetSocketAddress(MDNS_PORT)); // 받는 쪽은 이 포트에서 온 것만 믿는다.
        socket.setNetworkInterface(place.nif);
        socket.setTimeToLive(255);
        socket.setSoTimeout(1); // 이미 와 있는 것만 읽는다.
        socket.joinGroup(group, place.nif);
    }

    /**
     * 아이폰 앱의 답이 들리는지 적어 둔다. 답은 하는데 접속해 오지 않으면 통로가 아니라 접속에 문제가 있는 것이다.
     */
    private void listenForPhone() throws IOException {
        long now = SystemClock.elapsedRealtime();
        DatagramPacket packet = new DatagramPacket(new byte[MAX_PACKET], MAX_PACKET);
        boolean heard = false;
        try {
            for (int i = 0; i < PACKETS_PER_HELLO; i++) {
                packet.setLength(MAX_PACKET);
                socket.receive(packet);
                heard |= Announcement.isAnswer(packet.getData(), packet.getLength());
            }
        } catch (SocketTimeoutException e) {
            // 온 것을 다 읽었다.
        }
        if (heard) {
            if (phoneHeardAt == null) {
                log.add("아이폰 앱의 답이 들림");
            }
            phoneHeardAt = now;
        } else if (phoneHeardAt != null && now - phoneHeardAt > SILENCE_MS) {
            log.add("아이폰 앱의 답이 들리지 않음");
            phoneHeardAt = null;
        }
    }

    private void send(byte[] packet) throws IOException {
        socket.send(new DatagramPacket(packet, packet.length, group));
    }

    /** 알리던 이름을 거둔다. 그러지 않으면 아이폰이 이제 없는 곳에 한동안 접속하려 든다. */
    private void withdraw() {
        if (announcement != null && socket != null) {
            try {
                send(announcement.goodbye());
            } catch (IOException e) {
                // 통로가 먼저 사라졌다.
            }
        }
        announcement = null;
        told.clear();
    }

    private void leave() {
        withdraw();
        closeSocket();
        place = null;
        phoneHeardAt = null;
    }

    private void closeSocket() {
        if (socket != null) {
            socket.close();
            socket = null;
        }
    }

    private void tell(String line) {
        if (told.add(line)) {
            log.add(line);
        }
    }
}
