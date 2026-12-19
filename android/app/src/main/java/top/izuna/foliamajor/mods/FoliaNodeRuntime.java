// 当前文件：Folia 安卓端的 Node 运行时（官方 Node 24.20.0，libnode.so）。
//
// 模组的 main 入口在进程内的官方 Node 里跑。这里的 native 方法只负责起 Node 并传入目录；
// 宿主脚本 assets/node/modHost.cjs 在 127.0.0.1 的随机端口上提供 mod 宿主 HTTP 接口
// （POST /host 发请求，GET /events 拉事件），FoliaModsPlugin 把渲染端的调用转过去。
// 不再有 nodejs-mobile 的 Java↔Node 消息通道或 Electron 替身。

package top.izuna.foliamajor.mods;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/**
 * 进程内的官方 Node 运行时。
 *
 * 生命周期：App 起来时 {@link #start} 一次，Node 在自己的线程里跑，进程活着就一直活着。
 * 模组的 main 入口由 assets/node/modHost.cjs 加载、激活；渲染端通过 {@link FoliaModsPlugin} 问它。
 */
public final class FoliaNodeRuntime {

    private static final String TAG = "FoliaNode";

    /** 随包带走的 JS 宿主脚本目录（assets/node/）。 */
    private static final String HOST_ASSETS = "node";

    /** 复制到 filesDir 后的宿主目录。 */
    private static final String HOST_DIR = "node";

    /** 模组与它们的数据：userData/mods、userData/mods-data、userData/mods-cache。 */
    private static final String USER_DATA_DIR = "folia-userdata";

    private static final String PORT_FILE = "node-port";

    private static final MediaType JSON = MediaType.get("application/json; charset=utf-8");

    private static final Object LOCK = new Object();
    private static final AtomicLong SEQ = new AtomicLong(1);

    private static final OkHttpClient HTTP = new OkHttpClient.Builder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(180, TimeUnit.SECONDS)
            .writeTimeout(30, TimeUnit.SECONDS)
            .build();

    private static final OkHttpClient EVENTS_HTTP = new OkHttpClient.Builder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .build();

    private static final Handler mainHandler = new Handler(Looper.getMainLooper());
    private static final CopyOnWriteArrayList<MessageListener> listeners = new CopyOnWriteArrayList<>();

    private static volatile boolean started = false;
    private static volatile boolean ready = false;
    private static volatile String failure = null;
    private static volatile Thread nodeThread = null;
    private static volatile boolean eventsStarted = false;

    /** Node 线程发回来的事件（模组日志、rpc 回话、状态变化）。 */
    public interface MessageListener {
        /** @param channel 通道名，当前只有 `event`。 @param payload JSON 文本。 */
        void onNodeMessage(String channel, String payload);
    }

    static {
        System.loadLibrary("folia_node");
    }

    /** 在 Node 线程上启动 host 脚本；阻塞到 Node 退出。 */
    private static native int startNode(String entry, String modsDir, String dataDir,
                                        String filesDir, String cacheDir);

    private FoliaNodeRuntime() {
    }

    /** 起 Node。重复调用只生效一次。 */
    public static void start(Context context, Runnable onReady) {
        synchronized (LOCK) {
            if (started) return;
            started = true;
            ready = false;
            failure = null;
        }

        final Context appContext = context.getApplicationContext();
        appContextRef = appContext;
        final File filesDir = appContext.getFilesDir();
        final File hostDir = new File(filesDir, HOST_DIR);
        final File userDataDir = resolveUserDataDir(appContext);
        final File modsDir = new File(userDataDir, "mods");
        final File cacheDir = appContext.getCacheDir();

        try {
            if (!modsDir.isDirectory() && !modsDir.mkdirs() && !modsDir.isDirectory()) {
                fail("建不了模组目录：" + modsDir, null);
                return;
            }
            copyAssets(appContext, HOST_ASSETS, hostDir);
        } catch (IOException error) {
            fail("复制宿主脚本失败", error);
            return;
        }

        applyFfmpegEnvironment();

        final String entry = new File(hostDir, "bootstrap.cjs").getAbsolutePath();
        final String modsPath = modsDir.getAbsolutePath();
        final String dataPath = userDataDir.getAbsolutePath();
        final String filesPath = filesDir.getAbsolutePath();
        final String cachePath = cacheDir.getAbsolutePath();

        nodeThread = new Thread(() -> {
            try {
                Log.i(TAG, "starting Node " + entry + " (" + System.getProperty("os.arch") + ")");
                int code = startNode(entry, modsPath, dataPath, filesPath, cachePath);
                Log.i(TAG, "Node exited with code " + code);
                if (!ready) fail("Node 在宿主就绪前退出，状态码 " + code, null);
            } catch (Throwable error) {
                fail("Node 线程异常退出", error);
            }
        }, "FoliaNode");
        nodeThread.start();

        // 端口文件由宿主在首次扫描、载入模组之后才写出：看到它就说明 host 已经可用。
        new Thread(() -> {
            int port = waitForPort(userDataDir, 30000L);
            if (port <= 0) {
                if (!ready) fail("Node 宿主启动超时", null);
                return;
            }
            synchronized (LOCK) {
                ready = true;
                failure = null;
            }
            Log.i(TAG, "Node 宿主已就绪，端口 " + port);
            startEventPump(port);
            if (onReady != null) mainHandler.post(onReady);
        }, "FoliaNodeReady").start();
    }

    private static int waitForPort(File dataDir, long limitMs) {
        File portFile = new File(dataDir, PORT_FILE);
        long deadline = System.currentTimeMillis() + limitMs;
        while (System.currentTimeMillis() < deadline && started) {
            int port = readPort(portFile);
            if (port > 0) return port;
            try {
                Thread.sleep(100L);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                return 0;
            }
        }
        return 0;
    }

    private static int readPort(File portFile) {
        try {
            if (!portFile.isFile() || portFile.length() == 0) return 0;
            String text = new String(readAllBytes(portFile), StandardCharsets.UTF_8).trim();
            return text.isEmpty() ? 0 : Integer.parseInt(text);
        } catch (Exception ignored) {
            return 0;
        }
    }

    private static int port(Context context) {
        return readPort(new File(resolveUserDataDir(context), PORT_FILE));
    }

    private static void startEventPump(int port) {
        synchronized (LOCK) {
            if (eventsStarted) return;
            eventsStarted = true;
        }
        Thread pump = new Thread(() -> {
            long since = 0;
            String base = "http://127.0.0.1:" + port + "/events?wait=15000&since=";
            while (started) {
                try {
                    Request request = new Request.Builder().url(base + since).get().build();
                    try (Response response = EVENTS_HTTP.newCall(request).execute()) {
                        if (response.body() == null) continue;
                        JSONObject answer = new JSONObject(response.body().string());
                        JSONArray events = answer.optJSONArray("events");
                        if (events != null) {
                            for (int index = 0; index < events.length(); index += 1) {
                                JSONObject event = events.optJSONObject(index);
                                if (event == null) continue;
                                String payload = event.optString("json", "");
                                if (!payload.isEmpty()) dispatchFromNode("event", payload);
                            }
                        }
                        since = answer.optLong("next", since);
                    }
                } catch (Throwable error) {
                    if (!started) break;
                    Log.w(TAG, "读取 Node 事件失败", error);
                    try {
                        Thread.sleep(500L);
                    } catch (InterruptedException interrupted) {
                        Thread.currentThread().interrupt();
                        break;
                    }
                }
            }
        }, "FoliaNodeEvents");
        pump.setDaemon(true);
        pump.start();
    }

    /** 把一条事件从 Node 送到 Java 侧（转主线程交给监听者）。 */
    static void dispatchFromNode(String channel, String payload) {
        mainHandler.post(() -> {
            for (MessageListener listener : listeners) {
                try {
                    listener.onNodeMessage(channel, payload);
                } catch (Throwable error) {
                    Log.w(TAG, "一个 Node 消息监听者抛了：" + error);
                }
            }
        });
    }

    /** 订阅 Node 的事件。 */
    public static void addListener(MessageListener listener) {
        listeners.add(listener);
    }

    /** 取消订阅。 */
    public static void removeListener(MessageListener listener) {
        listeners.remove(listener);
    }

    /**
     * 向宿主发一个操作（对应 assets/node/modHost.cjs 的 operations 表），等它的应答。
     * 在调用者线程同步执行，网络请求最长等待 180 秒。
     */
    static JSONObject request(Context context, String op, JSONObject args) throws IOException, org.json.JSONException {
        int port = port(context);
        if (port <= 0) throw new IOException(ready ? "node-port-missing" : failure == null ? "node-not-ready" : failure);
        JSONObject message = new JSONObject();
        message.put("id", String.valueOf(SEQ.getAndIncrement()));
        message.put("op", op);
        message.put("args", args == null ? new JSONObject() : args);
        Request request = new Request.Builder()
                .url("http://127.0.0.1:" + port + "/host")
                .post(RequestBody.create(message.toString(), JSON))
                .build();
        try (Response response = HTTP.newCall(request).execute()) {
            String body = response.body() == null ? "{}" : response.body().string();
            return new JSONObject(body);
        }
    }

    /** Node 起来了没有。 */
    public static boolean isReady() {
        return ready && port(appContextRef) > 0;
    }

    /** 起不来的原因；null 表示没失败。 */
    public static String getFailure() {
        return failure;
    }

    private static Context appContextRef = null;

    private static void fail(String message, Throwable error) {
        String reason = error == null ? message : message + ": " + error.getMessage();
        failure = reason;
        ready = false;
        Log.e(TAG, reason, error);
    }

    /** 模组的 userData 根目录（mods / mods-data / mods-cache 都在它下面）。 */
    public static File getUserDataDir(Context context) {
        return resolveUserDataDir(context);
    }

    /** 优先外部 files 目录（用户可见），不可用时退回内部 filesDir。 */
    private static File resolveUserDataDir(Context context) {
        try {
            File external = context.getExternalFilesDir(null);
            if (external != null) {
                File dir = new File(external, USER_DATA_DIR);
                if (dir.isDirectory() || dir.mkdirs()) return dir;
            }
        } catch (Throwable error) {
            Log.w(TAG, "外部目录不可用，退回内部目录", error);
        }
        return new File(context.getFilesDir(), USER_DATA_DIR);
    }

    /** 把 ffmpeg 能力写进环境变量，供 Node 宿主读取（app/build.gradle 的 ffmpeg-kit-full）。 */
    private static void applyFfmpegEnvironment() {
        boolean available = false;
        try {
            Class.forName("com.arthenica.ffmpegkit.FFmpegKitConfig");
            available = true;
        } catch (Throwable missing) {
            available = false;
        }
        setEnv("FOLIA_FFMPEG_AVAILABLE", available ? "1" : "0");
        if (available) setEnv("FOLIA_FFMPEG_VERSION", "8.1.9");
        Log.i(TAG, "ffmpeg 能力：" + (available ? "内置 ffmpeg-kit 8.1.9" : "未内置"));
    }

    private static void setEnv(String key, String value) {
        try {
            android.system.Os.setenv(key, value, true);
        } catch (Throwable error) {
            Log.w(TAG, "设置环境变量 " + key + " 失败", error);
        }
    }

    /* -------------------------------------------------------------- assets */

    /** 把 assets/node/ 整个复制到 filesDir/node/（每次启动覆盖为包内的版本）。 */
    private static void copyAssets(Context context, String assetPath, File target) throws IOException {
        if (!target.isDirectory() && !target.mkdirs() && !target.isDirectory()) {
            throw new IOException("建不了目录：" + target);
        }
        String[] children = context.getAssets().list(assetPath);
        if (children == null) return;
        for (String child : children) {
            String childAsset = assetPath + "/" + child;
            File childTarget = new File(target, child);
            String[] nested = context.getAssets().list(childAsset);
            if (nested != null && nested.length > 0) {
                copyAssets(context, childAsset, childTarget);
                continue;
            }
            File parent = childTarget.getParentFile();
            if (parent != null && !parent.isDirectory() && !parent.mkdirs() && !parent.isDirectory()) {
                throw new IOException("建不了目录：" + parent);
            }
            try (InputStream input = context.getAssets().open(childAsset);
                 OutputStream output = new FileOutputStream(childTarget)) {
                byte[] buffer = new byte[16 * 1024];
                int read;
                while ((read = input.read(buffer)) > 0) output.write(buffer, 0, read);
            }
        }
    }

    private static byte[] readAllBytes(File file) throws IOException {
        try (InputStream input = new java.io.FileInputStream(file);
             java.io.ByteArrayOutputStream output = new java.io.ByteArrayOutputStream()) {
            byte[] buffer = new byte[16 * 1024];
            int read;
            while ((read = input.read(buffer)) > 0) output.write(buffer, 0, read);
            return output.toByteArray();
        }
    }
}
