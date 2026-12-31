const HOST_NAME = "com.mpv_custom.web_bridge";

const DEFAULT_SETTINGS = {
  autoPause: true,
  resumeTime: true,
  reuseWebWindow: true,
  stripPlaylist: true
};

const DEFAULT_TITLE = "用 mpv 播放目前影片 (Alt+M)";

const BILI_TRACKING_PARAMS = [
  "spm_id_from",
  "vd_source",
  "from_source",
  "buvid",
  "is_story_h5",
  "plat_id",
  "share_from",
  "share_medium",
  "share_plat",
  "share_session_id",
  "share_source",
  "share_tag",
  "timestamp",
  "unique_k",
  "up_id",
  "trackid"
];

const YT_STRIP_PARAMS = [
  "list",
  "index",
  "start_radio",
  "pp",
  "si",
  "feature"
];

let badgeClearTimer = null;

async function getSettings() {
  try {
    const stored = await chrome.storage.sync.get(DEFAULT_SETTINGS);
    return { ...DEFAULT_SETTINGS, ...stored };
  } catch (_) {
    return { ...DEFAULT_SETTINGS };
  }
}

function cleanUrl(rawUrl, stripPlaylist, stripTime) {
  if (!rawUrl || typeof rawUrl !== "string") {
    return null;
  }
  let url;
  try {
    url = new URL(rawUrl);
  } catch (_) {
    return null;
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    return null;
  }

  const host = url.hostname.toLowerCase();

  if (
    host === "bilibili.com" ||
    host.endsWith(".bilibili.com") ||
    host === "b23.tv" ||
    host.endsWith(".b23.tv")
  ) {
    for (const key of BILI_TRACKING_PARAMS) {
      url.searchParams.delete(key);
    }
  } else if (
    host === "youtube.com" ||
    host.endsWith(".youtube.com") ||
    host === "youtu.be"
  ) {
    const isPlaylistPage = url.pathname.startsWith("/playlist");
    if (!isPlaylistPage && stripPlaylist && (url.pathname === "/watch" || host === "youtu.be")) {
      for (const key of YT_STRIP_PARAMS) {
        url.searchParams.delete(key);
      }
    }
  }

  if (stripTime) {
    url.searchParams.delete("t");
    url.searchParams.delete("time_continue");
  }

  return url.toString();
}

async function inspectAndPauseTab(tabId, opts) {
  if (typeof tabId !== "number" || tabId < 0) {
    return { startSeconds: 0, paused: false };
  }
  try {
    const results = await chrome.scripting.executeScript({
      target: { tabId },
      func: (options) => {
        const videos = Array.from(document.querySelectorAll("video"));
        if (videos.length === 0) {
          return { startSeconds: 0, paused: false };
        }

        const getArea = (el) => {
          try {
            const rect = el.getBoundingClientRect();
            return Math.max(0, rect.width) * Math.max(0, rect.height);
          } catch (_) {
            return 0;
          }
        };

        const playing = videos.filter((v) => !v.paused && !v.ended && v.readyState >= 2);
        let target = null;

        if (playing.length > 0) {
          playing.sort((a, b) => getArea(b) - getArea(a));
          target = playing[0];
        } else {
          const ready = videos.filter((v) => v.readyState >= 1);
          if (ready.length > 0) {
            ready.sort((a, b) => getArea(b) - getArea(a));
            target = ready[0];
          }
        }

        if (!target) {
          return { startSeconds: 0, paused: false };
        }

        const isLive =
          !Number.isFinite(target.duration) ||
          target.duration <= 0 ||
          /live\.bilibili\.com|\/live(\/|$)/i.test(location.href);

        let paused = false;
        if (options.autoPause && !target.paused) {
          try {
            target.pause();
            paused = true;
          } catch (_) {}
        }

        let startSeconds = 0;
        if (
          options.resumeTime &&
          !isLive &&
          Number.isFinite(target.currentTime) &&
          target.currentTime >= 5 &&
          target.currentTime < target.duration - 5
        ) {
          startSeconds = Math.floor(target.currentTime);
        }

        return { startSeconds, paused };
      },
      args: [
        {
          autoPause: Boolean(opts && opts.autoPause),
          resumeTime: Boolean(opts && opts.resumeTime)
        }
      ]
    });

    if (Array.isArray(results) && results[0] && results[0].result) {
      return results[0].result;
    }
  } catch (_) {
    // Restricted or non-scriptable page: fail silently
  }
  return { startSeconds: 0, paused: false };
}

function setBadge(text, color, title, autoClearMs) {
  if (badgeClearTimer !== null) {
    clearTimeout(badgeClearTimer);
    badgeClearTimer = null;
  }

  chrome.action.setBadgeText({ text: text || "" }).catch(() => {});
  if (color) {
    chrome.action.setBadgeBackgroundColor({ color }).catch(() => {});
  }
  chrome.action.setTitle({ title: title || DEFAULT_TITLE }).catch(() => {});

  if (autoClearMs && autoClearMs > 0) {
    badgeClearTimer = setTimeout(() => {
      badgeClearTimer = null;
      chrome.action.setBadgeText({ text: "" }).catch(() => {});
      chrome.action.setTitle({ title: DEFAULT_TITLE }).catch(() => {});
    }, autoClearMs);
  }
}

function sendNativeMessage(payload) {
  return new Promise((resolve, reject) => {
    try {
      chrome.runtime.sendNativeMessage(HOST_NAME, payload, (response) => {
        const err = chrome.runtime.lastError;
        if (err) {
          reject(new Error(err.message || "Native messaging error"));
          return;
        }
        resolve(response || { ok: false, error: "Empty response from native host" });
      });
    } catch (err) {
      reject(err instanceof Error ? err : new Error(String(err)));
    }
  });
}

function formatNativeError(errMsg) {
  const lower = String(errMsg || "").toLowerCase();
  if (lower.includes("not found") || lower.includes("forbidden")) {
    return "尚未註冊本機橋接，請雙擊 mpv-web-bridge-install.bat";
  }
  return `傳送失敗：${errMsg || "未知錯誤"}`;
}

async function dispatchToMpv({ action, rawUrl, tabId, isCurrentPage }) {
  const settings = await getSettings();
  if (!cleanUrl(rawUrl, settings.stripPlaylist, false)) {
    setBadge("!", "#EF4444", "不支援此頁面或網址（僅支援 http/https）", 5000);
    return;
  }

  setBadge("...", "#FF8232", "正在傳送到 mpv...", 0);

  let startSeconds = 0;
  if (isCurrentPage && (action === "play" || action === "new_window")) {
    const info = await inspectAndPauseTab(tabId, {
      autoPause: settings.autoPause,
      resumeTime: settings.resumeTime
    });
    startSeconds = info.startSeconds || 0;
  }

  const cleaned = cleanUrl(rawUrl, settings.stripPlaylist, startSeconds > 0);
  if (!cleaned) {
    setBadge("!", "#EF4444", "不支援此頁面或網址（僅支援 http/https）", 5000);
    return;
  }

  const payload = {
    action,
    url: cleaned,
    start: startSeconds,
    reuse: settings.reuseWebWindow
  };

  try {
    const res = await sendNativeMessage(payload);
    if (res && res.ok) {
      if (action === "append") {
        setBadge("+1", "#38BDF8", "已加入 mpv 待播清單", 2200);
      } else {
        const modeTitle =
          res.mode === "reused"
            ? "已在現有網頁 mpv 視窗切換影片"
            : res.mode === "new_window_protected_local"
            ? "已開新 mpv 視窗播放（保護現有本地影片）"
            : "已啟動 mpv 播放";
        setBadge("OK", "#22C55E", modeTitle, 2200);
      }
    } else {
      const errText = (res && res.error) || "本機橋接回傳失敗";
      setBadge("!", "#EF4444", formatNativeError(errText), 5000);
    }
  } catch (err) {
    setBadge("!", "#EF4444", formatNativeError(err.message), 5000);
  }
}

function createContextMenus() {
  chrome.contextMenus.removeAll(() => {
    void chrome.runtime.lastError;

    const items = [
      {
        id: "mpv-play-link",
        title: "用 mpv 播放此連結",
        contexts: ["link", "video"]
      },
      {
        id: "mpv-append-link",
        title: "加入 mpv 待播清單",
        contexts: ["link", "video"]
      },
      {
        id: "mpv-new-link",
        title: "在新 mpv 視窗播放",
        contexts: ["link", "video"]
      },
      {
        id: "mpv-play-page",
        title: "用 mpv 播放目前影片",
        contexts: ["page"]
      },
      {
        id: "mpv-append-page",
        title: "加入 mpv 待播清單",
        contexts: ["page"]
      },
      {
        id: "mpv-new-page",
        title: "在新 mpv 視窗播放",
        contexts: ["page"]
      }
    ];

    for (const item of items) {
      chrome.contextMenus.create(item, () => {
        void chrome.runtime.lastError;
      });
    }
  });
}

chrome.runtime.onInstalled.addListener(() => {
  createContextMenus();
});

chrome.runtime.onStartup.addListener(() => {
  createContextMenus();
});

chrome.action.onClicked.addListener((tab) => {
  if (!tab) return;
  dispatchToMpv({
    action: "play",
    rawUrl: tab.url,
    tabId: tab.id,
    isCurrentPage: true
  });
});

chrome.commands.onCommand.addListener(async (command) => {
  if (command !== "play-current-tab") return;
  try {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (!tab) return;
    await dispatchToMpv({
      action: "play",
      rawUrl: tab.url,
      tabId: tab.id,
      isCurrentPage: true
    });
  } catch (_) {}
});

const MENU_ACTIONS = {
  "mpv-play-link": { action: "play", fromTarget: true },
  "mpv-append-link": { action: "append", fromTarget: true },
  "mpv-new-link": { action: "new_window", fromTarget: true },
  "mpv-play-page": { action: "play", fromTarget: false },
  "mpv-append-page": { action: "append", fromTarget: false },
  "mpv-new-page": { action: "new_window", fromTarget: false }
};

chrome.contextMenus.onClicked.addListener((info, tab) => {
  const spec = MENU_ACTIONS[info.menuItemId];
  if (!spec) return;

  const tabUrl = (tab && tab.url) || "";
  const tabId = tab ? tab.id : -1;
  let rawUrl = tabUrl;
  let isCurrentPage = true;

  if (spec.fromTarget) {
    const isHttp = (u) => typeof u === "string" && /^https?:\/\//i.test(u);
    if (isHttp(info.linkUrl)) {
      rawUrl = info.linkUrl;
      isCurrentPage = info.linkUrl === tabUrl;
    } else if (info.mediaType === "video" && isHttp(info.srcUrl)) {
      rawUrl = info.srcUrl;
      isCurrentPage = info.srcUrl === tabUrl;
    }
  }

  dispatchToMpv({ action: spec.action, rawUrl, tabId, isCurrentPage });
});

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (!message || message.type !== "ping") {
    return false;
  }

  sendNativeMessage({ action: "ping" })
    .then((response) => {
      sendResponse({ ok: true, data: response });
    })
    .catch((err) => {
      sendResponse({
        ok: false,
        error: err.message || String(err),
        hint: formatNativeError(err.message)
      });
    });

  return true;
});
