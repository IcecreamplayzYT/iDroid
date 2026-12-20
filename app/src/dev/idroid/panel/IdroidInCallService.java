// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.net.Uri;
import android.telecom.Call;
import android.telecom.CallAudioState;
import android.telecom.InCallService;
import android.telecom.VideoProfile;
import android.util.Log;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Android InCallService that exposes active cellular calls to {@link TelephonyLink} when iDroid
 * is selected as the default phone app ({@code RoleManager.ROLE_DIALER}). Works on stock,
 * unrooted Android without privileged permissions; the baseband/modem continues routing voice
 * audio natively in hardware while iDroid controls call state, DTMF, mute, hold, and audio route.
 */
public final class IdroidInCallService extends InCallService {
    private static final String TAG = "iDroid";

    static final class CallSnapshot {
        final String id;
        final String number;
        final String name;
        final String state;
        final boolean outgoing;
        final boolean canHold;
        final long connectTimeMs;

        CallSnapshot(String id, String number, String name, String state,
                     boolean outgoing, boolean canHold, long connectTimeMs) {
            this.id = id;
            this.number = number;
            this.name = name;
            this.state = state;
            this.outgoing = outgoing;
            this.canHold = canHold;
            this.connectTimeMs = connectTimeMs;
        }
    }

    private static final Object LOCK = new Object();
    private static IdroidInCallService active;
    private static final Map<String, Call> calls = new LinkedHashMap<>();
    private static final Map<Call, String> callIds = new LinkedHashMap<>();
    private static final Map<Call, Call.Callback> callbacks = new LinkedHashMap<>();
    private static int nextId = 1;

    @Override
    public void onCreate() {
        super.onCreate();
        synchronized (LOCK) {
            active = this;
        }
        TelephonyLink.onAudioStateChanged(getCallAudioState());
    }

    @Override
    public void onDestroy() {
        synchronized (LOCK) {
            for (Map.Entry<Call, Call.Callback> e : callbacks.entrySet()) {
                e.getKey().unregisterCallback(e.getValue());
            }
            callbacks.clear();
            calls.clear();
            callIds.clear();
            if (active == this) active = null;
        }
        TelephonyLink.onCallsChanged();
        super.onDestroy();
    }

    @Override
    public void onCallAdded(Call call) {
        super.onCallAdded(call);
        final String id;
        Call.Callback cb = new Call.Callback() {
            @Override
            public void onStateChanged(Call c, int state) {
                TelephonyLink.onCallEvent("changed", snapshotOf(c));
            }

            @Override
            public void onDetailsChanged(Call c, Call.Details details) {
                TelephonyLink.onCallEvent("changed", snapshotOf(c));
            }
        };
        synchronized (LOCK) {
            id = "call-" + (nextId++);
            calls.put(id, call);
            callIds.put(call, id);
            callbacks.put(call, cb);
        }
        call.registerCallback(cb);
        TelephonyLink.onCallEvent("added", snapshotOf(call));
    }

    @Override
    public void onCallRemoved(Call call) {
        CallSnapshot snap = snapshotOf(call);
        Call.Callback cb;
        synchronized (LOCK) {
            cb = callbacks.remove(call);
            String id = callIds.remove(call);
            if (id != null) calls.remove(id);
        }
        if (cb != null) call.unregisterCallback(cb);
        if (snap != null) {
            TelephonyLink.onCallEvent("removed", new CallSnapshot(
                    snap.id, snap.number, snap.name, "disconnected",
                    snap.outgoing, false, snap.connectTimeMs));
        }
        super.onCallRemoved(call);
    }

    @Override
    public void onCallAudioStateChanged(CallAudioState audioState) {
        super.onCallAudioStateChanged(audioState);
        TelephonyLink.onAudioStateChanged(audioState);
    }

    static List<CallSnapshot> currentCalls() {
        List<Call> copy;
        synchronized (LOCK) {
            copy = new ArrayList<>(calls.values());
        }
        List<CallSnapshot> out = new ArrayList<>(copy.size());
        for (Call c : copy) {
            CallSnapshot s = snapshotOf(c);
            if (s != null) out.add(s);
        }
        return out;
    }

    static boolean answer(String id) {
        Call c = find(id);
        if (c == null) return false;
        c.answer(VideoProfile.STATE_AUDIO_ONLY);
        return true;
    }

    static boolean hangup(String id) {
        Call c = find(id);
        if (c == null) return false;
        int state = callStateOf(c);
        if (state == Call.STATE_RINGING) c.reject(false, null);
        else c.disconnect();
        return true;
    }

    static boolean hold(String id, boolean hold) {
        Call c = find(id);
        if (c == null) return false;
        if (hold) c.hold();
        else c.unhold();
        return true;
    }

    static boolean playDtmf(String id, char digit) {
        Call c = find(id);
        if (c == null) return false;
        c.playDtmfTone(digit);
        return true;
    }

    static boolean stopDtmf(String id) {
        Call c = find(id);
        if (c == null) return false;
        c.stopDtmfTone();
        return true;
    }

    static boolean setMutedState(boolean muted) {
        IdroidInCallService svc;
        synchronized (LOCK) {
            svc = active;
        }
        if (svc == null) return false;
        svc.setMuted(muted);
        return true;
    }

    static boolean setRoute(String route) {
        IdroidInCallService svc;
        synchronized (LOCK) {
            svc = active;
        }
        if (svc == null || route == null) return false;
        int mask;
        switch (route) {
            case "speaker":
                mask = CallAudioState.ROUTE_SPEAKER;
                break;
            case "bluetooth":
                mask = CallAudioState.ROUTE_BLUETOOTH;
                break;
            case "wired":
                mask = CallAudioState.ROUTE_WIRED_HEADSET;
                break;
            case "earpiece":
            default:
                mask = CallAudioState.ROUTE_EARPIECE;
                break;
        }
        try {
            svc.setAudioRoute(mask);
            return true;
        } catch (RuntimeException e) {
            Log.w(TAG, "cannot set call audio route " + route, e);
            return false;
        }
    }

    static String routeName(CallAudioState state) {
        if (state == null) return "earpiece";
        switch (state.getRoute()) {
            case CallAudioState.ROUTE_SPEAKER:
                return "speaker";
            case CallAudioState.ROUTE_BLUETOOTH:
                return "bluetooth";
            case CallAudioState.ROUTE_WIRED_HEADSET:
                return "wired";
            default:
                return "earpiece";
        }
    }

    private static Call find(String id) {
        synchronized (LOCK) {
            if (id != null && !id.isEmpty()) return calls.get(id);
            if (!calls.isEmpty()) return calls.values().iterator().next();
            return null;
        }
    }

    private static CallSnapshot snapshotOf(Call call) {
        String id;
        synchronized (LOCK) {
            id = callIds.get(call);
        }
        if (id == null) return null;
        Call.Details d = call.getDetails();
        Uri handle = d != null ? d.getHandle() : null;
        String number = handle != null ? handle.getSchemeSpecificPart() : "";
        if (number == null) number = "";
        String name = d != null && d.getCallerDisplayName() != null ? d.getCallerDisplayName() : "";
        int state = callStateOf(call);
        boolean outgoing = state == Call.STATE_DIALING
                || state == Call.STATE_CONNECTING
                || (d != null && d.getCallDirection() == Call.Details.DIRECTION_OUTGOING);
        boolean canHold = d != null && (d.getCallCapabilities() & Call.Details.CAPABILITY_HOLD) != 0;
        long connectTime = d != null ? d.getConnectTimeMillis() : 0L;
        return new CallSnapshot(id, number, name, stateName(state), outgoing, canHold, connectTime);
    }

    @SuppressWarnings("deprecation")
    private static int callStateOf(Call call) {
        if (android.os.Build.VERSION.SDK_INT >= 31) {
            return call.getDetails().getState();
        }
        return call.getState();
    }

    private static String stateName(int state) {
        switch (state) {
            case Call.STATE_RINGING:
                return "ringing";
            case Call.STATE_DIALING:
            case Call.STATE_CONNECTING:
                return "dialing";
            case Call.STATE_ACTIVE:
                return "active";
            case Call.STATE_HOLDING:
                return "holding";
            case Call.STATE_DISCONNECTING:
            case Call.STATE_DISCONNECTED:
                return "disconnected";
            default:
                return "unknown";
        }
    }
}
