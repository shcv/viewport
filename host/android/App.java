package org.viewport.app;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.database.Cursor;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.OpenableColumns;
import android.util.Base64;
import android.view.WindowInsets;
import android.webkit.JavascriptInterface;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import java.io.IOException;
import java.io.OutputStream;
import org.json.JSONObject;

/** Shows a browser build without a network. The files are in the package. */
public final class App extends Activity {
    private static final String ORIGIN = "https://viewport.invalid/";
    private static final int OPEN = 1, SAVE = 2;
    private WebView view;
    private ValueCallback<Uri[]> opening;
    /** What to write once the user has chosen where. */
    private byte[] saving;
    private int savingId;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        FrameLayout root = new FrameLayout(this);
        view = new WebView(this);
        root.addView(view);
        setContentView(root);
        getWindow().getDecorView().setSystemUiVisibility(
                android.view.View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR
                | android.view.View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
        if (Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            root.setOnApplyWindowInsetsListener((v, insets) -> {
                Insets i = insets.getInsets(WindowInsets.Type.systemBars()
                        | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                v.setPadding(i.left, i.top, i.right, i.bottom);
                return WindowInsets.CONSUMED;
            });
        }
        WebSettings s = view.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setAllowFileAccess(false);
        s.setAllowContentAccess(false);
        s.setMediaPlaybackRequiresUserGesture(true);
        view.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView v, WebResourceRequest request) {
                return true;
            }

            @Override public WebResourceResponse shouldInterceptRequest(WebView v, WebResourceRequest request) {
                String url = request.getUrl().toString();
                String path = url.startsWith(ORIGIN) ? url.substring(ORIGIN.length()) : "";
                String type = path.endsWith(".html") ? "text/html" : path.endsWith(".js") ? "text/javascript"
                        : path.endsWith(".wasm") ? "application/wasm" : "application/octet-stream";
                try {
                    return new WebResourceResponse(type, type.equals("application/wasm") ? null : "UTF-8",
                            getAssets().open(path));
                } catch (IOException error) {
                    return new WebResourceResponse("text/plain", "UTF-8", null);
                }
            }
        });
        view.setWebChromeClient(new WebChromeClient() {
            @Override public boolean onShowFileChooser(WebView v, ValueCallback<Uri[]> done, FileChooserParams params) {
                if (opening != null) opening.onReceiveValue(null);
                opening = done;
                Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
                        .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, params.getMode() == FileChooserParams.MODE_OPEN_MULTIPLE);
                if (!start(intent, OPEN)) {
                    opening = null;
                    return false;
                }
                return true;
            }
        });
        // The only page that this view shows is the one in the package.
        view.addJavascriptInterface(new Object() {
            @JavascriptInterface public void save(int id, String name, String data) {
                byte[] bytes = Base64.decode(data, Base64.DEFAULT);
                runOnUiThread(() -> {
                    if (saving != null) {
                        saved(id, null, "Another file is being saved");
                        return;
                    }
                    saving = bytes;
                    savingId = id;
                    Intent intent = new Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("application/octet-stream").putExtra(Intent.EXTRA_TITLE, name);
                    if (!start(intent, SAVE)) {
                        saving = null;
                        saved(id, null, "This device has no place for files");
                    }
                });
            }
        }, "ViewportAndroid");
        view.loadUrl(ORIGIN + "index.html");
    }

    private boolean start(Intent intent, int code) {
        try {
            startActivityForResult(intent, code);
            return true;
        } catch (ActivityNotFoundException error) {
            return false;
        }
    }

    /** Neither means that the user canceled. */
    private void saved(int id, String name, String problem) {
        if (view == null) return;
        view.evaluateJavascript("viewportSaved(" + id + "," + (name == null ? "null" : JSONObject.quote(name)) + ","
                + (problem == null ? "null" : JSONObject.quote(problem)) + ")", null);
    }

    @Override protected void onActivityResult(int code, int result, Intent data) {
        super.onActivityResult(code, result, data);
        if (code == OPEN && opening != null) {
            Uri[] chosen = null;
            if (result == RESULT_OK && data != null) {
                if (data.getClipData() != null) {
                    chosen = new Uri[data.getClipData().getItemCount()];
                    for (int i = 0; i < chosen.length; i++) chosen[i] = data.getClipData().getItemAt(i).getUri();
                } else if (data.getData() != null) {
                    chosen = new Uri[] { data.getData() };
                }
            }
            opening.onReceiveValue(chosen);
            opening = null;
        } else if (code == SAVE && saving != null) {
            byte[] bytes = saving;
            int id = savingId;
            Uri place = result == RESULT_OK && data != null ? data.getData() : null;
            saving = null;
            if (place == null) {
                saved(id, null, null);
                return;
            }
            new Thread(() -> {
                String name = "file", problem = null;
                try (OutputStream out = getContentResolver().openOutputStream(place, "wt")) {
                    if (out == null) throw new IOException("The file cannot be written");
                    out.write(bytes);
                } catch (IOException | RuntimeException error) {
                    problem = String.valueOf(error.getMessage());
                }
                try (Cursor c = getContentResolver().query(place, new String[] { OpenableColumns.DISPLAY_NAME }, null, null, null)) {
                    if (c != null && c.moveToFirst() && c.getString(0) != null) name = c.getString(0);
                } catch (RuntimeException error) {
                    // It is only the name to show.
                }
                String shown = name.replace('/', '_'), why = problem;
                runOnUiThread(() -> saved(id, shown, why));
            }).start();
        }
    }

    /** Closes a menu or dialog, or leaves a field, like Escape. */
    @Override public void onBackPressed() {
        view.evaluateJavascript("window.viewport ? window.viewport.dispatch('key', { text: 'Escape' }) : false", handled -> {
            if (!"true".equals(handled)) moveTaskToBack(true);
        });
    }

    @Override protected void onDestroy() {
        view.destroy();
        view = null;
        super.onDestroy();
    }
}
