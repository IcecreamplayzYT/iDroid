// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import android.Manifest;
import android.app.Activity;
import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.database.ContentObserver;
import android.database.Cursor;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.provider.MediaStore;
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
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.EnumMap;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * Read-only MediaStore gallery bridge for iOS's Photos app ({@code /usr/libexec/idroid-photos})
 * over {@code photos.sock} ({@code /dev/idroid-photos}).
 *
 * <p>Uses the same length-prefixed JSON + 64 KiB chunked streaming protocol as
 * {@link AndroidFolder}. The guest never supplies raw Android URIs: it requests items by opaque
 * {@code img:<id>} / {@code vid:<id>} tokens validated against {@link MediaStore}.
 */
final class PhotosLink {
    private static final String TAG = "iDroid";
    static final String ENABLED = "photos_bridge";
    static final int REQ_PERMISSIONS = 0x5048;

    private static final EnumMap<Device, LocalSocket> active = new EnumMap<>(Device.class);
    private static final ThreadPoolExecutor workers = new ThreadPoolExecutor(3, 3, 0, TimeUnit.SECONDS,
            new ArrayBlockingQueue<>(8));
    private static final Object WATCH_LOCK = new Object();
    private static long mediaGeneration = 1;
    private static HandlerThread observerThread;
    private static ContentObserver observer;
    private static Context observedApp;

    private PhotosLink() { }

    static boolean optedIn(Context c) {
        return c.getSharedPreferences("panel", Context.MODE_PRIVATE).getBoolean(ENABLED, false);
    }

    static boolean hasPermissions(Context c) {
        if (Build.VERSION.SDK_INT >= 33) {
            return c.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
                    || c.checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED;
        }
        return c.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED;
    }

    static void toggle(Activity a, boolean on) {
        SharedPreferences prefs = a.getSharedPreferences("panel", Context.MODE_PRIVATE);
        prefs.edit().putBoolean(ENABLED, on).apply();
        Device device = Device.current(a);
        if (!on) {
            stop(device);
            return;
        }
        if (!hasPermissions(a)) {
            if (Build.VERSION.SDK_INT >= 33) {
                a.requestPermissions(new String[] {
                        Manifest.permission.READ_MEDIA_IMAGES,
                        Manifest.permission.READ_MEDIA_VIDEO
                }, REQ_PERMISSIONS);
            } else {
                a.requestPermissions(new String[] {
                        Manifest.permission.READ_EXTERNAL_STORAGE
                }, REQ_PERMISSIONS);
            }
        } else {
            start(a, device);
        }
    }

    static void onPermissionsResult(Activity a, int request) {
        if (request == REQ_PERMISSIONS && optedIn(a) && hasPermissions(a)) {
            start(a, Device.current(a));
        }
    }

    static synchronized void stop(Device device) {
        LocalSocket socket = active.remove(device);
        if (socket == null) return;
        try {
            android.system.Os.shutdown(socket.getFileDescriptor(), android.system.OsConstants.SHUT_RDWR);
        } catch (android.system.ErrnoException e) {
            Log.w(TAG, "cannot shut down photos listener", e);
        }
        if (active.isEmpty()) stopObserver();
    }

    static synchronized void start(Context context, Device device) {
        if (!device.ios()) return;
        Context app = context.getApplicationContext();
        if (!optedIn(app) || !hasPermissions(app)) {
            stop(device);
            return;
        }
        File home = device.home(app);
        File path = new File(home, "photos.sock");
        if (active.containsKey(device) && path.exists()) return;
        stop(device);
        startObserver(app);
        path.delete();
        LocalSocket socket = new LocalSocket(LocalSocket.SOCKET_STREAM);
        LocalServerSocket server;
        try {
            socket.bind(new LocalSocketAddress(path.getPath(), LocalSocketAddress.Namespace.FILESYSTEM));
            server = new LocalServerSocket(socket.getFileDescriptor());
        } catch (IOException e) {
            try { socket.close(); } catch (IOException close) { e.addSuppressed(close); }
            Log.e(TAG, "cannot start photos listener", e);
            return;
        }
        active.put(device, socket);
        new Thread(() -> {
            try {
                for (;;) {
                    LocalSocket client = server.accept();
                    try {
                        workers.execute(() -> serve(app, client));
                    } catch (RejectedExecutionException busy) {
                        try { client.close(); } catch (IOException ignored) { }
                    }
                }
            } catch (IOException e) {
                synchronized (PhotosLink.class) {
                    if (active.remove(device, socket)) Log.i(TAG, "photos listener stopped");
                }
            } finally {
                try { socket.close(); } catch (IOException ignored) { }
            }
        }, "photos-link").start();
    }

    private static synchronized void startObserver(Context app) {
        if (observer != null) return;
        observerThread = new HandlerThread("photos-observer");
        observerThread.start();
        observer = new ContentObserver(new Handler(observerThread.getLooper())) {
            @Override
            public void onChange(boolean selfChange) {
                synchronized (WATCH_LOCK) {
                    mediaGeneration++;
                    WATCH_LOCK.notifyAll();
                }
            }
        };
        observedApp = app;
        ContentResolver cr = app.getContentResolver();
        cr.registerContentObserver(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, observer);
        cr.registerContentObserver(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, true, observer);
    }

    private static synchronized void stopObserver() {
        if (observer != null && observedApp != null) {
            observedApp.getContentResolver().unregisterContentObserver(observer);
        }
        observer = null;
        observedApp = null;
        if (observerThread != null) {
            observerThread.quitSafely();
            observerThread = null;
        }
        synchronized (WATCH_LOCK) {
            mediaGeneration++;
            WATCH_LOCK.notifyAll();
        }
    }

    private static void frame(DataOutputStream out, byte[] bytes) throws IOException {
        out.writeInt(bytes.length);
        out.write(bytes);
    }

    private static void serve(Context app, LocalSocket peer) {
        try (LocalSocket socket = peer) {
            socket.setSoTimeout(60_000);
            DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
            DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
            int length = in.readInt();
            if (length < 1 || length > 65536) return;
            byte[] bytes = new byte[length];
            in.readFully(bytes);
            JSONObject req = new JSONObject(new String(bytes, StandardCharsets.UTF_8));
            String op = req.optString("op", "");
            if ("list".equals(op)) {
                long since = req.optLong("since", 0L);
                int limit = Math.max(1, Math.min(500, req.optInt("limit", 100)));
                JSONObject res = new JSONObject();
                res.put("generation", currentGeneration());
                res.put("items", listMedia(app, since, limit));
                frame(out, res.toString().getBytes(StandardCharsets.UTF_8));
                out.flush();
            } else if ("read".equals(op)) {
                serveRead(app, req.optString("id", ""), out);
            } else if ("watch".equals(op)) {
                long seen = req.optLong("generation", 0L);
                long timeoutMs = Math.max(1000L, Math.min(55_000L, req.optLong("timeout_ms", 30_000L)));
                long gen = waitForGeneration(seen, timeoutMs);
                JSONObject res = new JSONObject();
                res.put("generation", gen);
                res.put("changed", gen != seen);
                frame(out, res.toString().getBytes(StandardCharsets.UTF_8));
                out.flush();
            } else {
                JSONObject err = new JSONObject().put("error", "unknown_op");
                frame(out, err.toString().getBytes(StandardCharsets.UTF_8));
                out.flush();
            }
        } catch (IOException | JSONException ignored) {
        }
    }

    private static long currentGeneration() {
        synchronized (WATCH_LOCK) {
            return mediaGeneration;
        }
    }

    private static long waitForGeneration(long seen, long timeoutMs) {
        long deadline = System.currentTimeMillis() + timeoutMs;
        synchronized (WATCH_LOCK) {
            while (mediaGeneration == seen) {
                long left = deadline - System.currentTimeMillis();
                if (left <= 0) break;
                try {
                    WATCH_LOCK.wait(left);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
            return mediaGeneration;
        }
    }

    private static JSONArray listMedia(Context app, long sinceSec, int limit) throws JSONException {
        JSONArray items = new JSONArray();
        ContentResolver cr = app.getContentResolver();
        if (Build.VERSION.SDK_INT < 33 ||
                app.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED) {
            queryCollection(cr, MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "img:", false, sinceSec, limit, items);
        }
        if (items.length() < limit && (Build.VERSION.SDK_INT < 33 ||
                app.checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED)) {
            queryCollection(cr, MediaStore.Video.Media.EXTERNAL_CONTENT_URI, "vid:", true, sinceSec,
                    limit - items.length(), items);
        }
        return items;
    }

    private static void queryCollection(ContentResolver cr, Uri uri, String prefix, boolean isVideo,
                                        long sinceSec, int limit, JSONArray out) throws JSONException {
        String[] proj = {
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.MIME_TYPE,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_MODIFIED,
                MediaStore.MediaColumns.DATE_TAKEN,
                MediaStore.MediaColumns.BUCKET_DISPLAY_NAME
        };
        String sel = sinceSec > 0 ? MediaStore.MediaColumns.DATE_MODIFIED + " > ?" : null;
        String[] selArgs = sinceSec > 0 ? new String[] { Long.toString(sinceSec) } : null;
        String sort = MediaStore.MediaColumns.DATE_MODIFIED + " DESC";
        try (Cursor c = cr.query(uri, proj, sel, selArgs, sort)) {
            if (c == null) return;
            int count = 0;
            while (c.moveToNext() && count < limit) {
                long size = c.getLong(3);
                if (size <= 0) continue;
                JSONObject item = new JSONObject();
                item.put("id", prefix + c.getLong(0));
                item.put("name", c.isNull(1) ? "" : c.getString(1));
                item.put("mime", c.isNull(2) ? (isVideo ? "video/mp4" : "image/jpeg") : c.getString(2));
                item.put("size", size);
                item.put("modified", c.getLong(4));
                item.put("taken_ms", c.getLong(5));
                item.put("video", isVideo);
                item.put("album", c.isNull(6) ? "" : c.getString(6));
                out.put(item);
                count++;
            }
        } catch (SecurityException | IllegalArgumentException e) {
            Log.w(TAG, "cannot query MediaStore", e);
        }
    }

    private static void serveRead(Context app, String token, DataOutputStream out) throws IOException, JSONException {
        Uri uri = parseToken(token);
        if (uri == null) {
            frame(out, new JSONObject().put("error", "missing").toString().getBytes(StandardCharsets.UTF_8));
            out.flush();
            return;
        }
        ContentResolver cr = app.getContentResolver();
        try (InputStream in = cr.openInputStream(uri)) {
            if (in == null) {
                frame(out, new JSONObject().put("error", "missing").toString().getBytes(StandardCharsets.UTF_8));
                out.flush();
                return;
            }
            JSONObject header = new JSONObject().put("ok", true).put("id", token);
            frame(out, header.toString().getBytes(StandardCharsets.UTF_8));
            byte[] buf = new byte[65536];
            int n;
            while ((n = in.read(buf)) > 0) {
                out.writeInt(n);
                out.write(buf, 0, n);
            }
            out.writeInt(0);
            out.flush();
        } catch (SecurityException | IOException e) {
            frame(out, new JSONObject().put("error", "unreadable").toString().getBytes(StandardCharsets.UTF_8));
            out.flush();
        }
    }

    private static Uri parseToken(String token) {
        if (token == null) return null;
        final Uri base;
        final String num;
        if (token.startsWith("img:")) {
            base = MediaStore.Images.Media.EXTERNAL_CONTENT_URI;
            num = token.substring(4);
        } else if (token.startsWith("vid:")) {
            base = MediaStore.Video.Media.EXTERNAL_CONTENT_URI;
            num = token.substring(4);
        } else {
            return null;
        }
        try {
            long id = Long.parseLong(num);
            if (id < 0) return null;
            return ContentUris.withAppendedId(base, id);
        } catch (NumberFormatException e) {
            return null;
        }
    }
}
