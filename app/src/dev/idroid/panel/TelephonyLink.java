// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.app.role.RoleManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.telecom.CallAudioState;
import android.telecom.PhoneAccountHandle;
import android.telecom.TelecomManager;
import android.telephony.SignalStrength;
import android.telephony.SubscriptionInfo;
import android.telephony.SubscriptionManager;
import android.telephony.TelephonyCallback;
import android.telephony.TelephonyDisplayInfo;
import android.telephony.TelephonyManager;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;

/**
 * Bridges Android's cellular telephony stack ({@link TelecomManager}, {@link IdroidInCallService},
 * and {@link SubscriptionManager}) to the iOS guest daemon ({@code /usr/libexec/idroid-telephony})
 * and Phone.app hook ({@code /usr/libexec/idroid-telephony.dylib}) over {@code telephony.sock}
 * ({@code /dev/idroid-telephony}).
 *
 * <p>Uses length-prefixed UTF-8 JSON frames (4-byte big-endian length + payload) in both
 * directions, matching {@link AndroidFolder}. Supports Dual-SIM devices, per-SIM signal strength
 * and 5G/LTE display type, and stock unrooted Android.
 */
final class TelephonyLink {
    private static final String TAG = "iDroid";
    static final String ENABLED = "telephony_bridge";
    static final int REQ_ROLE_DIALER = 0x5445;
    static final int REQ_PERMISSIONS = 0x5446;

    private static final EnumMap<Device, LocalSocket> active = new EnumMap<>(Device.class);
    private static final CopyOnWriteArrayList<ClientSession> clients = new CopyOnWriteArrayList<>();
    private static final Executor callbackExecutor = Executors.newSingleThreadExecutor();
    private static volatile Context appContext;
    private static volatile boolean audioMuted;
    private static volatile String audioRoute = "earpiece";
    private static volatile int signalLevel = -1;
    private static volatile String displayNetworkType = "";
    private static Object telephonyCallback;

    private static final class ClientSession {
        final LocalSocket socket;
        final DataOutputStream out;

        ClientSession(LocalSocket socket) throws IOException {
            this.socket = socket;
            this.out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
        }

        synchronized void send(JSONObject msg) throws IOException {
            byte[] data = msg.toString().getBytes(StandardCharsets.UTF_8);
            out.writeInt(data.length);
            out.write(data);
            out.flush();
        }
    }

    private TelephonyLink() { }

    static boolean optedIn(Context c) {
        return c.getSharedPreferences("panel", Context.MODE_PRIVATE).getBoolean(ENABLED, false);
    }

    static boolean isDefaultDialer(Context c) {
        if (Build.VERSION.SDK_INT >= 29) {
            RoleManager rm = c.getSystemService(RoleManager.class);
            if (rm != null && rm.isRoleAvailable(RoleManager.ROLE_DIALER)) {
                return rm.isRoleHeld(RoleManager.ROLE_DIALER);
            }
        }
        TelecomManager tm = c.getSystemService(TelecomManager.class);
        return tm != null && c.getPackageName().equals(tm.getDefaultDialerPackage());
    }

    static boolean hasCallPermission(Context c) {
        return c.checkSelfPermission(Manifest.permission.CALL_PHONE) == PackageManager.PERMISSION_GRANTED;
    }

    static boolean hasPhoneStatePermission(Context c) {
        return c.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) == PackageManager.PERMISSION_GRANTED;
    }

    static boolean hasPermissions(Context c) {
        return hasCallPermission(c) && hasPhoneStatePermission(c);
    }

    static void toggle(Activity a, boolean on) {
        SharedPreferences prefs = a.getSharedPreferences("panel", Context.MODE_PRIVATE);
        prefs.edit().putBoolean(ENABLED, on).apply();
        Device device = Device.current(a);
        if (!on) {
            stop(device);
            return;
        }
        requestAccess(a);
        start(a, device);
    }

    static void requestAccess(Activity a) {
        if (!hasPermissions(a)) {
            a.requestPermissions(new String[] {
                    Manifest.permission.CALL_PHONE,
                    Manifest.permission.READ_PHONE_STATE,
                    Manifest.permission.ANSWER_PHONE_CALLS
            }, REQ_PERMISSIONS);
        }
        if (!isDefaultDialer(a)) {
            if (Build.VERSION.SDK_INT >= 29) {
                RoleManager rm = a.getSystemService(RoleManager.class);
                if (rm != null && rm.isRoleAvailable(RoleManager.ROLE_DIALER)) {
                    a.startActivityForResult(rm.createRequestRoleIntent(RoleManager.ROLE_DIALER), REQ_ROLE_DIALER);
                    return;
                }
            }
            Intent intent = new Intent(TelecomManager.ACTION_CHANGE_DEFAULT_DIALER)
                    .putExtra(TelecomManager.EXTRA_CHANGE_DEFAULT_DIALER_PACKAGE_NAME, a.getPackageName());
            try {
                a.startActivityForResult(intent, REQ_ROLE_DIALER);
            } catch (android.content.ActivityNotFoundException e) {
                Log.w(TAG, "no default dialer picker available", e);
            }
        }
    }

    static void onActivityResult(Activity a, int request, int result) {
        if (request == REQ_ROLE_DIALER && optedIn(a)) {
            start(a, Device.current(a));
            broadcastState();
        }
    }

    static void onPermissionsResult(Activity a, int request) {
        if (request == REQ_PERMISSIONS && optedIn(a)) {
            start(a, Device.current(a));
            broadcastState();
        }
    }

    static synchronized void stop(Device device) {
        LocalSocket socket = active.remove(device);
        if (socket == null) return;
        try {
            android.system.Os.shutdown(socket.getFileDescriptor(), android.system.OsConstants.SHUT_RDWR);
        } catch (android.system.ErrnoException e) {
            Log.w(TAG, "cannot shut down telephony listener", e);
        }
        for (ClientSession session : clients) {
            try { session.socket.close(); } catch (IOException ignored) { }
        }
        clients.clear();
        unregisterRadioListener();
    }

    static synchronized void start(Context context, Device device) {
        if (device != Device.PHONE) return;
        Context app = context.getApplicationContext();
        appContext = app;
        if (!optedIn(app)) {
            stop(device);
            return;
        }
        File home = device.home(app);
        File path = new File(home, "telephony.sock");
        if (active.containsKey(device) && path.exists()) {
            registerRadioListener(app);
            broadcastState();
            return;
        }
        stop(device);
        registerRadioListener(app);
        path.delete();
        LocalSocket socket = new LocalSocket(LocalSocket.SOCKET_STREAM);
        LocalServerSocket server;
        try {
            socket.bind(new LocalSocketAddress(path.getPath(), LocalSocketAddress.Namespace.FILESYSTEM));
            server = new LocalServerSocket(socket.getFileDescriptor());
        } catch (IOException e) {
            try { socket.close(); } catch (IOException close) { e.addSuppressed(close); }
            Log.e(TAG, "cannot start telephony listener", e);
            return;
        }
        active.put(device, socket);
        Log.i(TAG, "telephony: listening on " + path.getPath());
        new Thread(() -> {
            try {
                for (;;) {
                    LocalSocket client = server.accept();
                    new Thread(() -> serve(app, client), "telephony-client").start();
                }
            } catch (IOException e) {
                synchronized (TelephonyLink.class) {
                    if (active.remove(device, socket)) Log.i(TAG, "telephony listener stopped");
                }
            } finally {
                try { socket.close(); } catch (IOException ignored) { }
            }
        }, "telephony-link").start();
    }

    static void onCallEvent(String event, IdroidInCallService.CallSnapshot snap) {
        if (snap == null || clients.isEmpty()) return;
        try {
            JSONObject msg = new JSONObject();
            msg.put("type", "call");
            msg.put("event", event);
            msg.put("call", callToJson(snap));
            broadcast(msg);
        } catch (JSONException ignored) { }
    }

    static void onCallsChanged() {
        broadcastState();
    }

    static void onAudioStateChanged(CallAudioState state) {
        if (state == null) return;
        audioMuted = state.isMuted();
        audioRoute = IdroidInCallService.routeName(state);
        broadcastState();
    }

    private static void serve(Context app, LocalSocket peer) {
        ClientSession session = null;
        try (LocalSocket socket = peer) {
            session = new ClientSession(socket);
            clients.add(session);
            session.send(buildState(app));
            DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
            for (;;) {
                int len = in.readInt();
                if (len < 1 || len > 65536) break;
                byte[] buf = new byte[len];
                in.readFully(buf);
                JSONObject req = new JSONObject(new String(buf, StandardCharsets.UTF_8));
                JSONObject reply = handleCommand(app, req);
                if (reply != null) session.send(reply);
            }
        } catch (IOException | JSONException ignored) {
        } finally {
            if (session != null) clients.remove(session);
        }
    }

    private static JSONObject handleCommand(Context app, JSONObject req) throws JSONException {
        String op = req.optString("op", "");
        JSONObject reply = new JSONObject();
        reply.put("type", "reply");
        reply.put("op", op);
        switch (op) {
            case "state":
                return buildState(app);
            case "log":
                Log.i(TAG, "telephony-guest: " + req.optString("msg", ""));
                reply.put("ok", true);
                return reply;
            case "dial": {
                String number = req.optString("number", "").trim();
                int slot = req.optInt("slot", -1);
                boolean ok = placeCall(app, number, slot);
                reply.put("ok", ok);
                return reply;
            }
            case "answer":
                reply.put("ok", IdroidInCallService.answer(req.optString("id", "")));
                return reply;
            case "hangup":
                reply.put("ok", IdroidInCallService.hangup(req.optString("id", "")));
                return reply;
            case "hold":
                reply.put("ok", IdroidInCallService.hold(req.optString("id", ""), req.optBoolean("hold", true)));
                return reply;
            case "mute":
                reply.put("ok", IdroidInCallService.setMutedState(req.optBoolean("muted", false)));
                return reply;
            case "dtmf": {
                String digit = req.optString("digit", "");
                boolean ok = !digit.isEmpty() && IdroidInCallService.playDtmf(req.optString("id", ""), digit.charAt(0));
                reply.put("ok", ok);
                return reply;
            }
            case "stop_dtmf":
                reply.put("ok", IdroidInCallService.stopDtmf(req.optString("id", "")));
                return reply;
            case "route":
                reply.put("ok", IdroidInCallService.setRoute(req.optString("route", "earpiece")));
                return reply;
            default:
                reply.put("ok", false);
                reply.put("error", "unknown_op");
                return reply;
        }
    }

    @SuppressLint("MissingPermission")
    private static boolean placeCall(Context app, String number, int slot) {
        if (number.isEmpty()) return false;
        if (!hasCallPermission(app)) {
            Log.w(TAG, "telephony: CALL_PHONE permission missing");
            return false;
        }
        Uri uri = Uri.fromParts("tel", number, null);
        TelecomManager tm = app.getSystemService(TelecomManager.class);
        if (tm != null) {
            Bundle extras = new Bundle();
            if (slot >= 0) {
                try {
                    List<PhoneAccountHandle> accounts = tm.getCallCapablePhoneAccounts();
                    if (accounts != null && slot < accounts.size()) {
                        extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, accounts.get(slot));
                    }
                } catch (RuntimeException ignored) { }
            }
            try {
                tm.placeCall(uri, extras);
                Log.i(TAG, "telephony: placed call via TelecomManager");
                return true;
            } catch (RuntimeException e) {
                Log.w(TAG, "TelecomManager.placeCall failed, falling back to ACTION_CALL", e);
            }
        }
        try {
            Intent call = new Intent(Intent.ACTION_CALL, uri);
            call.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            app.startActivity(call);
            Log.i(TAG, "telephony: placed call via ACTION_CALL");
            return true;
        } catch (RuntimeException e) {
            Log.w(TAG, "cannot place call", e);
            return false;
        }
    }

    @SuppressLint("MissingPermission")
    private static JSONObject buildState(Context app) throws JSONException {
        JSONObject state = new JSONObject();
        state.put("type", "state");
        state.put("default_dialer", isDefaultDialer(app));
        state.put("muted", audioMuted);
        state.put("route", audioRoute);
        state.put("signal", signalLevel);
        state.put("network_type", displayNetworkType);

        JSONArray sims = new JSONArray();
        if (hasPhoneStatePermission(app)) {
            SubscriptionManager sm = app.getSystemService(SubscriptionManager.class);
            TelephonyManager baseTm = app.getSystemService(TelephonyManager.class);
            int defaultDataSub = SubscriptionManager.getDefaultDataSubscriptionId();
            List<SubscriptionInfo> list = sm != null ? sm.getActiveSubscriptionInfoList() : null;
            if (list != null) {
                for (SubscriptionInfo info : list) {
                    int subId = info.getSubscriptionId();
                    JSONObject s = new JSONObject();
                    s.put("slot", info.getSimSlotIndex());
                    s.put("sub_id", subId);
                    CharSequence carrier = info.getCarrierName();
                    s.put("carrier", carrier != null ? carrier.toString() : "");
                    CharSequence display = info.getDisplayName();
                    s.put("display_name", display != null ? display.toString() : "");
                    s.put("iso", info.getCountryIso() != null ? info.getCountryIso() : "");
                    boolean isData = subId == defaultDataSub || list.size() == 1;
                    s.put("data_active", isData);

                    int bars = signalLevel >= 0 ? signalLevel : 4;
                    String net = isData && !displayNetworkType.isEmpty() ? displayNetworkType : "";
                    if (baseTm != null) {
                        TelephonyManager subTm = baseTm.createForSubscriptionId(subId);
                        if (Build.VERSION.SDK_INT >= 28) {
                            try {
                                SignalStrength ss = subTm.getSignalStrength();
                                if (ss != null) bars = ss.getLevel();
                            } catch (RuntimeException ignored) { }
                        }
                        if (net.isEmpty()) {
                            try {
                                net = networkTypeLabel(subTm.getDataNetworkType(), 0);
                            } catch (RuntimeException ignored) { }
                        }
                    }
                    s.put("signal", Math.max(0, Math.min(4, bars)));
                    s.put("network_type", net);
                    sims.put(s);
                }
            }
        }
        state.put("sims", sims);

        JSONArray callArr = new JSONArray();
        for (IdroidInCallService.CallSnapshot c : IdroidInCallService.currentCalls()) {
            callArr.put(callToJson(c));
        }
        state.put("calls", callArr);
        return state;
    }

    private static String networkTypeLabel(int netType, int overrideType) {
        if (Build.VERSION.SDK_INT >= 30) {
            if (overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_NR_ADVANCED) return "5G+";
            if (overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_NR_NSA) return "5G";
            if (overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_LTE_ADVANCED_PRO) return "5GE";
            if (overrideType == TelephonyDisplayInfo.OVERRIDE_NETWORK_TYPE_LTE_CA) return "LTE";
        }
        switch (netType) {
            case TelephonyManager.NETWORK_TYPE_NR:
                return "5G";
            case TelephonyManager.NETWORK_TYPE_LTE:
                return "LTE";
            case TelephonyManager.NETWORK_TYPE_HSPAP:
            case TelephonyManager.NETWORK_TYPE_HSPA:
            case TelephonyManager.NETWORK_TYPE_HSDPA:
            case TelephonyManager.NETWORK_TYPE_HSUPA:
            case TelephonyManager.NETWORK_TYPE_UMTS:
            case TelephonyManager.NETWORK_TYPE_EVDO_0:
            case TelephonyManager.NETWORK_TYPE_EVDO_A:
            case TelephonyManager.NETWORK_TYPE_EVDO_B:
                return "3G";
            case TelephonyManager.NETWORK_TYPE_EDGE:
                return "E";
            case TelephonyManager.NETWORK_TYPE_GPRS:
                return "G";
            case TelephonyManager.NETWORK_TYPE_1xRTT:
            case TelephonyManager.NETWORK_TYPE_CDMA:
                return "1x";
            default:
                return "";
        }
    }

    private static JSONObject callToJson(IdroidInCallService.CallSnapshot c) throws JSONException {
        JSONObject o = new JSONObject();
        o.put("id", c.id);
        o.put("number", c.number);
        o.put("name", c.name);
        o.put("state", c.state);
        o.put("outgoing", c.outgoing);
        o.put("can_hold", c.canHold);
        o.put("connect_time_ms", c.connectTimeMs);
        return o;
    }

    private static void broadcastState() {
        Context app = appContext;
        if (app == null || clients.isEmpty()) return;
        try {
            broadcast(buildState(app));
        } catch (JSONException ignored) { }
    }

    private static void broadcast(JSONObject msg) {
        List<ClientSession> dead = null;
        for (ClientSession session : clients) {
            try {
                session.send(msg);
            } catch (IOException e) {
                if (dead == null) dead = new ArrayList<>();
                dead.add(session);
            }
        }
        if (dead != null) clients.removeAll(dead);
    }

    @SuppressLint("MissingPermission")
    private static void registerRadioListener(Context app) {
        if (Build.VERSION.SDK_INT < 31 || telephonyCallback != null) return;
        if (!hasPhoneStatePermission(app)) return;
        TelephonyManager tm = app.getSystemService(TelephonyManager.class);
        if (tm == null) return;
        RadioWatcher watcher = new RadioWatcher();
        try {
            tm.registerTelephonyCallback(callbackExecutor, watcher);
            telephonyCallback = watcher;
        } catch (RuntimeException e) {
            Log.w(TAG, "cannot register telephony callback", e);
        }
    }

    private static void unregisterRadioListener() {
        if (Build.VERSION.SDK_INT < 31 || telephonyCallback == null) return;
        Context app = appContext;
        if (app != null) {
            TelephonyManager tm = app.getSystemService(TelephonyManager.class);
            if (tm != null) {
                try {
                    tm.unregisterTelephonyCallback((TelephonyCallback) telephonyCallback);
                } catch (RuntimeException ignored) { }
            }
        }
        telephonyCallback = null;
    }

    @android.annotation.TargetApi(31)
    private static final class RadioWatcher extends TelephonyCallback
            implements TelephonyCallback.SignalStrengthsListener,
                       TelephonyCallback.DisplayInfoListener {
        @Override
        public void onSignalStrengthsChanged(SignalStrength signalStrength) {
            int level = signalStrength != null ? signalStrength.getLevel() : -1;
            if (level != signalLevel) {
                signalLevel = level;
                broadcastState();
            }
        }

        @Override
        public void onDisplayInfoChanged(TelephonyDisplayInfo info) {
            String next = info != null
                    ? networkTypeLabel(info.getNetworkType(), info.getOverrideNetworkType())
                    : "";
            if (!next.equals(displayNetworkType)) {
                displayNetworkType = next;
                broadcastState();
            }
        }
    }
}
