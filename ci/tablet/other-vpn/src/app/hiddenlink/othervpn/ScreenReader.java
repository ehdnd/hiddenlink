package app.hiddenlink.othervpn;

import android.accessibilityservice.AccessibilityService;
import android.view.accessibility.AccessibilityEvent;

/** 사용자가 켜 둔 TalkBack 노릇을 하며 아무것도 하지 않는다. 히든링크가 권한을 빌릴 때 꺼지지 않아야 한다. */
public final class ScreenReader extends AccessibilityService {
    @Override
    public void onAccessibilityEvent(AccessibilityEvent event) {
    }

    @Override
    public void onInterrupt() {
    }
}
