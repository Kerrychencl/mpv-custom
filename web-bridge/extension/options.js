const DEFAULT_SETTINGS = {
  autoPause: true,
  resumeTime: true,
  reuseWebWindow: true,
  stripPlaylist: true
};

const SETTING_KEYS = Object.keys(DEFAULT_SETTINGS);

const saveToast = document.getElementById("saveToast");
const testBtn = document.getElementById("testBtn");
const statusDot = document.getElementById("statusDot");
const statusText = document.getElementById("statusText");
const statusMeta = document.getElementById("statusMeta");

let toastTimer = null;

function showSavedToast() {
  saveToast.classList.add("visible");
  if (toastTimer !== null) {
    clearTimeout(toastTimer);
  }
  toastTimer = setTimeout(() => {
    saveToast.classList.remove("visible");
    toastTimer = null;
  }, 1500);
}

async function loadSettings() {
  try {
    const stored = await chrome.storage.sync.get(DEFAULT_SETTINGS);
    for (const key of SETTING_KEYS) {
      const el = document.getElementById(key);
      if (el) {
        el.checked = Boolean(stored[key]);
      }
    }
  } catch (_) {}
}

function bindSettingSwitches() {
  for (const key of SETTING_KEYS) {
    const el = document.getElementById(key);
    if (!el) continue;
    el.addEventListener("change", async () => {
      try {
        await chrome.storage.sync.set({ [key]: el.checked });
        showSavedToast();
      } catch (_) {}
    });
  }
}

function renderStatus(state, headline, metaLines) {
  statusDot.className = "dot" + (state === "ok" ? " ok" : state === "err" ? " err" : "");
  statusText.textContent = headline;
  statusMeta.innerHTML = "";
  for (const line of metaLines) {
    const div = document.createElement("div");
    div.textContent = line;
    statusMeta.appendChild(div);
  }
}

async function testConnection() {
  testBtn.disabled = true;
  renderStatus("", "正在測試本機橋接連線...", []);

  try {
    const res = await chrome.runtime.sendMessage({ type: "ping" });
    if (res && res.ok && res.data && res.data.ok) {
      const d = res.data;
      if (!d.mpv_exists) {
        renderStatus("err", "橋接已連線，但找不到 mpv.exe", [
          `預期路徑：${d.mpv_path || "未知"}`,
          "請確認 mpv.exe 位於專案根目錄，並重新執行 mpv-web-bridge-install.bat。"
        ]);
      } else {
        const winState = d.web_window_alive ? "執行中（可沿用）" : "未開啟（送播時自動啟動）";
        renderStatus("ok", `已連線（橋接版本 v${d.version || "1.0.0"}）`, [
          `mpv.exe 路徑：${d.mpv_path || "未知"}（已找到）`,
          `網頁專用視窗狀態：${winState}`
        ]);
      }
    } else {
      const msg = (res && (res.hint || res.error)) || "無法連線到本機橋接";
      renderStatus("err", "未連線", [
        msg,
        "請確認已執行專案根目錄的 mpv-web-bridge-install.bat。"
      ]);
    }
  } catch (err) {
    renderStatus("err", "未連線", [
      err && err.message ? err.message : String(err),
      "請確認已執行專案根目錄的 mpv-web-bridge-install.bat。"
    ]);
  } finally {
    testBtn.disabled = false;
  }
}

document.addEventListener("DOMContentLoaded", () => {
  loadSettings();
  bindSettingSwitches();
  testBtn.addEventListener("click", testConnection);
  testConnection();
});
