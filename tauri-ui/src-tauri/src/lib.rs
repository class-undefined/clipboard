use rusqlite::{params, Connection};
use std::collections::HashMap;
#[cfg(windows)]
use std::sync::atomic::{AtomicIsize, AtomicU32, Ordering};
use std::sync::Mutex;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::webview::PageLoadEvent;
use tauri::{Emitter, Manager, State, WindowEvent};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut, ShortcutState};
#[cfg(windows)]
static TARGET_WINDOW: AtomicIsize = AtomicIsize::new(0);
#[cfg(windows)]
static TARGET_FOCUS: AtomicIsize = AtomicIsize::new(0);
#[cfg(windows)]
static TARGET_THREAD: AtomicU32 = AtomicU32::new(0);
#[cfg(windows)]
static CLIPBOARD_APP: std::sync::OnceLock<tauri::AppHandle> = std::sync::OnceLock::new();

/// Guards against reacting to our own clipboard writes.
///
/// Writing the clipboard fires our own `WM_CLIPBOARDUPDATE` listener, which would make the
/// frontend call `capture()` and re-open the clipboard to read it back. arboard opens the
/// clipboard exclusively (5 attempts, 5ms apart), so that re-read can collide with the target
/// app's paste and make it silently paste nothing. The flag is one-shot rather than a pure time
/// window so that an unrelated copy shortly after ours is still recorded; the timestamp cap
/// means a failed write can never permanently swallow the next real copy.
static SELF_WRITE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static SELF_WRITE_AT_MS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn mark_self_write() {
    SELF_WRITE_AT_MS.store(now_ms(), Ordering::SeqCst);
    SELF_WRITE.store(true, Ordering::SeqCst);
}

fn take_self_write() -> bool {
    if !SELF_WRITE.swap(false, Ordering::SeqCst) {
        return false;
    }
    now_ms().saturating_sub(SELF_WRITE_AT_MS.load(Ordering::SeqCst)) < 1500
}

#[cfg(windows)]
unsafe extern "system" fn clipboard_listener_wnd_proc(
    hwnd: windows::Win32::Foundation::HWND,
    msg: u32,
    wparam: windows::Win32::Foundation::WPARAM,
    lparam: windows::Win32::Foundation::LPARAM,
) -> windows::Win32::Foundation::LRESULT {
    use windows::Win32::UI::WindowsAndMessaging::{DefWindowProcW, WM_CLIPBOARDUPDATE};
    if msg == WM_CLIPBOARDUPDATE {
        if take_self_write() {
            log::debug!("ignoring clipboard update triggered by our own write");
        } else if let Some(app) = CLIPBOARD_APP.get() {
            let _ = app.emit("clipboard-changed", ());
        }
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

#[cfg(windows)]
fn start_clipboard_listener(app: tauri::AppHandle) {
    use windows::core::w;
    use windows::Win32::System::DataExchange::AddClipboardFormatListener;
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::UI::WindowsAndMessaging::HWND_MESSAGE;
    use windows::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DispatchMessageW, GetMessageW, RegisterClassW, TranslateMessage,
        WNDCLASSW, WS_EX_NOACTIVATE,
    };
    let _ = CLIPBOARD_APP.set(app);
    std::thread::spawn(|| unsafe {
        let class = WNDCLASSW {
            lpfnWndProc: Some(clipboard_listener_wnd_proc),
            hInstance: GetModuleHandleW(None).unwrap().into(),
            lpszClassName: w!("ClipletClipboardListener"),
            ..Default::default()
        };
        if RegisterClassW(&class) == 0 {
            log::error!("failed to register clipboard listener window");
            return;
        }
        let hwnd = CreateWindowExW(
            WS_EX_NOACTIVATE,
            w!("ClipletClipboardListener"),
            w!("ClipletClipboardListener"),
            Default::default(),
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            Some(class.hInstance),
            None,
        );
        let Ok(hwnd) = hwnd else {
            return;
        };
        if hwnd.0.is_null() {
            return;
        }
        if let Err(error) = AddClipboardFormatListener(hwnd) {
            log::error!("failed to register clipboard listener: {error}");
            return;
        }
        let mut message = std::mem::zeroed();
        while GetMessageW(&mut message, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    });
}
struct Db(Mutex<Connection>);

/// The copy feedback sound, embedded so playback needs no resource path and works identically in
/// dev and a bundled build.
///
/// Played from Rust rather than the webview on purpose: Chromium gates audio behind the autoplay
/// policy and suspends media for a window that is not visible — and the two cases that matter most
/// are exactly those. Pasting hides the panel immediately after the copy, and a copy made in
/// another application is captured while the panel is hidden. In the webview the sound therefore
/// got cut off or never started.
#[cfg(windows)]
static COPY_SOUND: &[u8] = include_bytes!("../assets/copy.wav");

#[cfg(windows)]
fn play_copy_sound() {
    use windows::Win32::Media::Audio::{PlaySoundW, SND_ASYNC, SND_MEMORY, SND_NODEFAULT};
    unsafe {
        // SND_ASYNC returns immediately (the static buffer stays valid); SND_MEMORY plays the WAV
        // image in place; SND_NODEFAULT stays silent rather than beeping if the data is unusable.
        let _ = PlaySoundW(
            windows::core::PCWSTR(COPY_SOUND.as_ptr() as *const u16),
            None,
            SND_ASYNC | SND_MEMORY | SND_NODEFAULT,
        );
    }
}

#[cfg(not(windows))]
fn play_copy_sound() {}

#[tauri::command]
fn copy_sound() {
    play_copy_sound();
}

const DEFAULT_TOGGLE_HOTKEY: &str = "Alt+V";
static TOGGLE_HOTKEY: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

fn configured_hotkey() -> Option<String> {
    TOGGLE_HOTKEY.lock().ok().and_then(|guard| guard.clone())
}

fn set_configured_hotkey(accelerator: String) {
    if let Ok(mut guard) = TOGGLE_HOTKEY.lock() {
        *guard = Some(accelerator);
    }
}

/// Set while the settings window is capturing a new shortcut.
///
/// Without it, pressing the *current* hotkey to re-enter it would also fire the real action and
/// summon the panel mid-recording.
static HOTKEY_RECORDING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

#[tauri::command]
fn set_hotkey_recording(recording: bool) {
    HOTKEY_RECORDING.store(recording, Ordering::SeqCst);
}

/// Match the configured accelerator by parsing rather than by string equality, so equivalent
/// spellings still match.
fn is_toggle_hotkey(sc: &Shortcut) -> bool {
    configured_hotkey()
        .and_then(|raw| raw.parse::<Shortcut>().ok())
        .is_some_and(|parsed| &parsed == sc)
}

/// Change the panel-toggle hotkey.
///
/// Mirrors the macOS behaviour (App.swift `applyShortcut`): the new binding is registered first,
/// and if another application already owns it the previous binding is restored and the caller is
/// told — the user is never left without a working hotkey.
#[tauri::command]
fn set_hotkey(app: tauri::AppHandle, accelerator: String, db: State<Db>) -> Result<(), String> {
    let raw = accelerator.trim();
    let next: Shortcut = raw.parse().map_err(|_| "invalid_hotkey".to_string())?;
    let previous = configured_hotkey();
    if previous
        .as_deref()
        .and_then(|old| old.parse::<Shortcut>().ok())
        .is_some_and(|old| old == next)
    {
        return Ok(());
    }
    // Release the old binding first, otherwise re-registering the same physical key is rejected.
    if let Some(old) = previous.as_deref() {
        let _ = app.global_shortcut().unregister(old);
    }
    if let Err(error) = app.global_shortcut().register(raw) {
        log::warn!("failed to register hotkey {raw}: {error}");
        if let Some(old) = previous.as_deref() {
            if let Err(restore) = app.global_shortcut().register(old) {
                log::error!("failed to restore hotkey {old}: {restore}");
            }
        }
        return Err("hotkey_taken".into());
    }
    set_configured_hotkey(raw.to_string());
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    c.execute(
        "insert into settings(key,value) values('hotkey_toggle',?1) \
         on conflict(key) do update set value=excluded.value",
        params![raw],
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

#[tauri::command]
fn read_hotkey() -> String {
    configured_hotkey().unwrap_or_else(|| DEFAULT_TOGGLE_HOTKEY.to_string())
}
fn ensure_storage(c: &Connection) {
    let _ = c.execute("alter table clips add column data text", []);
    let _ = c.execute("alter table clips add column payload text", []);
    let _ = c.execute("alter table clips add column pinned integer default 0", []);
    let _ = c.execute("alter table clips add column source text", []);
    let _ = c.execute("alter table clips add column group_name text", []);
    let _ = c.execute(
        "create table if not exists settings(key text primary key,value text not null)",
        [],
    );
    for (key, value) in [
        ("language", "zh"),
        ("launch_at_login", "true"),
        ("record_clipboard", "true"),
        ("direct_paste", "true"),
        ("history_retention", "month"),
        ("excluded_apps", ""),
        ("groups", "[]"),
        ("hotkey_toggle", DEFAULT_TOGGLE_HOTKEY),
        ("panel_opacity", "0.72"),
    ] {
        let _ = c.execute(
            "insert or ignore into settings(key,value) values(?1,?2)",
            params![key, value],
        );
    }
}
/// Delete history entries that have aged out of the retention window, returning how many went.
///
/// Pinned *and* grouped clips are preserved, matching the macOS design ("收藏和分组内容保留"):
/// deleting only `pinned = 0` silently threw away content the user had deliberately filed.
/// Cached PNGs of expired image clips are removed too — deleting only the rows left the files in
/// `image-cache/` forever.
fn prune_expired(c: &Connection) -> usize {
    ensure_storage(c);
    let retention: String = c
        .query_row(
            "select value from settings where key='history_retention'",
            [],
            |r| r.get(0),
        )
        .unwrap_or_else(|_| "month".into());
    let Some(days) = (match retention.as_str() {
        "day" => Some(1),
        "week" => Some(7),
        "month" => Some(30),
        _ => None, // "never"
    }) else {
        return 0;
    };
    let cutoff = (chrono::Utc::now() - chrono::Duration::days(days)).to_rfc3339();
    const EXPIRED: &str =
        "pinned=0 and group_name is null and copied_at < ?1";

    // `data` holds the cached file path for image rows only (file clips keep theirs in `preview`),
    // so this can never match a user's real file.
    let mut paths: Vec<String> = Vec::new();
    if let Ok(mut stmt) = c.prepare(&format!(
        "select data from clips where {EXPIRED} and kind='image'"
    )) {
        if let Ok(rows) = stmt.query_map(params![cutoff], |r| r.get::<_, Option<String>>(0)) {
            paths = rows.filter_map(Result::ok).flatten().collect();
        }
    }
    let removed = c
        .execute(
            &format!("delete from clips where {EXPIRED}"),
            params![cutoff],
        )
        .unwrap_or(0);
    for path in paths {
        let _ = std::fs::remove_file(path);
    }
    removed
}

#[cfg(test)]
mod retention_tests {
    use super::*;

    fn db_with(retention: &str) -> Connection {
        let db = Connection::open_in_memory().unwrap();
        db.execute(
            "create table if not exists clips(id text primary key,kind text,title text,preview text,\
             copied_at text,data text,payload text,pinned integer default 0,source text)",
            [],
        )
        .unwrap();
        ensure_storage(&db);
        db.execute(
            "update settings set value=?1 where key='history_retention'",
            params![retention],
        )
        .unwrap();
        db
    }

    fn insert(db: &Connection, id: &str, days_ago: i64, pinned: i64, group: Option<&str>, kind: &str) {
        let at = (chrono::Utc::now() - chrono::Duration::days(days_ago)).to_rfc3339();
        db.execute(
            "insert into clips(id,kind,title,preview,copied_at,pinned,source,group_name) \
             values(?1,?2,'t','p',?3,?4,'App',?5)",
            params![id, kind, at, pinned, group],
        )
        .unwrap();
    }

    fn ids(db: &Connection) -> Vec<String> {
        let mut stmt = db.prepare("select id from clips order by id").unwrap();
        stmt.query_map([], |r| r.get(0))
            .unwrap()
            .filter_map(Result::ok)
            .collect()
    }

    #[test]
    fn prunes_only_unpinned_ungrouped_expired() {
        let db = db_with("month");
        insert(&db, "old_plain", 40, 0, None, "text");
        insert(&db, "old_pinned", 40, 1, None, "text");
        insert(&db, "old_grouped", 40, 0, Some("work"), "text");
        insert(&db, "recent", 1, 0, None, "text");

        assert_eq!(prune_expired(&db), 1);
        // Pinned and grouped content must survive, matching the macOS design.
        assert_eq!(ids(&db), vec!["old_grouped", "old_pinned", "recent"]);
    }

    #[test]
    fn never_retention_keeps_everything() {
        let db = db_with("never");
        insert(&db, "ancient", 3650, 0, None, "text");
        assert_eq!(prune_expired(&db), 0);
        assert_eq!(ids(&db), vec!["ancient"]);
    }

    #[test]
    fn each_window_uses_its_own_cutoff() {
        for (setting, old, kept) in [("day", 2, 0), ("week", 8, 5), ("month", 40, 10)] {
            let db = db_with(setting);
            insert(&db, "expired", old, 0, None, "text");
            insert(&db, "kept", kept, 0, None, "text");
            assert_eq!(prune_expired(&db), 1, "{setting} should expire exactly one row");
            assert_eq!(ids(&db), vec!["kept"], "{setting} kept the wrong row");
        }
    }

    #[test]
    fn removes_the_cached_image_and_leaves_other_files_alone() {
        let db = db_with("day");
        let dir = std::env::temp_dir();
        let cached = dir.join("cliplet-prune-cached.png");
        let unrelated = dir.join("cliplet-prune-unrelated.txt");
        std::fs::write(&cached, b"png").unwrap();
        std::fs::write(&unrelated, b"keep").unwrap();

        let at = (chrono::Utc::now() - chrono::Duration::days(9)).to_rfc3339();
        db.execute(
            "insert into clips(id,kind,title,preview,copied_at,data,pinned,source) \
             values('img','image','t','p',?1,?2,0,'App')",
            params![at, cached.to_string_lossy()],
        )
        .unwrap();
        // A cached path that belongs to a grouped clip must not be touched.
        let grouped = dir.join("cliplet-prune-grouped.png");
        std::fs::write(&grouped, b"png").unwrap();
        db.execute(
            "insert into clips(id,kind,title,preview,copied_at,data,pinned,source,group_name) \
             values('img2','image','t','p',?1,?2,0,'App','work')",
            params![at, grouped.to_string_lossy()],
        )
        .unwrap();

        assert_eq!(prune_expired(&db), 1);
        assert!(!cached.exists(), "expired image cache should be deleted");
        assert!(grouped.exists(), "grouped image must survive with its file");
        assert!(unrelated.exists(), "unrelated files must never be deleted");

        let _ = std::fs::remove_file(&grouped);
        let _ = std::fs::remove_file(&unrelated);
    }
}

#[cfg(test)]
mod delete_clip_tests {
    use super::*;

    fn fresh_db() -> Connection {
        let db = Connection::open_in_memory().unwrap();
        db.execute(
            "create table if not exists clips(id text primary key,kind text,title text,preview text,\
             copied_at text,data text,payload text,pinned integer default 0,source text)",
            [],
        )
        .unwrap();
        ensure_storage(&db);
        db
    }

    fn count(db: &Connection) -> i64 {
        db.query_row("select count(*) from clips", [], |r| r.get(0))
            .unwrap()
    }

    #[test]
    fn removing_an_image_clip_also_removes_its_cache_file() {
        let db = fresh_db();
        let cached = std::env::temp_dir().join("cliplet-delete-cached.png");
        std::fs::write(&cached, b"png").unwrap();
        db.execute(
            "insert into clips(id,kind,title,preview,copied_at,data,pinned,source) \
             values('img','image','t','p','2026-09-13T10:00:00Z',?1,0,'App')",
            params![cached.to_string_lossy()],
        )
        .unwrap();

        assert_eq!(delete_clip_row(&db, "img").unwrap(), 1);
        assert_eq!(count(&db), 0);
        assert!(!cached.exists(), "the cached image should be deleted with the row");
    }

    #[test]
    fn removing_a_file_clip_never_touches_the_users_file() {
        let db = fresh_db();
        // A real file the user owns, whose path is stored in `preview` (file clips never put it in
        // `data`, which is what makes this safe).
        let owned = std::env::temp_dir().join("cliplet-delete-user-file.txt");
        std::fs::write(&owned, b"important").unwrap();
        db.execute(
            "insert into clips(id,kind,title,preview,copied_at,data,pinned,source) \
             values('f','file','n',?1,'2026-09-13T10:00:00Z',null,0,'App')",
            params![owned.to_string_lossy()],
        )
        .unwrap();

        assert_eq!(delete_clip_row(&db, "f").unwrap(), 1);
        assert!(owned.exists(), "deleting a clip must never delete a user file");

        let _ = std::fs::remove_file(&owned);
    }

    #[test]
    fn removing_a_missing_clip_is_a_no_op() {
        let db = fresh_db();
        assert_eq!(delete_clip_row(&db, "nope").unwrap(), 0);
    }

    #[test]
    fn deleting_a_group_removes_only_its_own_clips() {
        let db = fresh_db();
        for (id, group) in [("a", Some("work")), ("b", Some("work")), ("c", Some("ideas")), ("d", None)] {
            db.execute(
                "insert into clips(id,kind,title,preview,copied_at,pinned,source,group_name) \
                 values(?1,'text','t','p','2026-09-13T10:00:00Z',0,'App',?2)",
                params![id, group],
            )
            .unwrap();
        }

        assert_eq!(delete_group_rows(&db, "work").unwrap(), 2);
        let ids: Vec<String> = {
            let mut stmt = db.prepare("select id from clips order by id").unwrap();
            stmt.query_map([], |r| r.get(0)).unwrap().filter_map(Result::ok).collect()
        };
        // Other groups and the ungrouped clip are untouched.
        assert_eq!(ids, vec!["c", "d"]);
    }

    #[test]
    fn deleting_a_group_removes_cached_images_but_never_user_files() {
        let db = fresh_db();
        let dir = std::env::temp_dir();
        let cached = dir.join("cliplet-group-cached.png");
        let owned = dir.join("cliplet-group-user.txt");
        std::fs::write(&cached, b"png").unwrap();
        std::fs::write(&owned, b"keep").unwrap();

        db.execute(
            "insert into clips(id,kind,title,preview,copied_at,data,pinned,source,group_name) \
             values('img','image','t','p','2026-09-13T10:00:00Z',?1,0,'App','work')",
            params![cached.to_string_lossy()],
        )
        .unwrap();
        // A file clip in the same group: its path lives in `preview`, so it must survive.
        db.execute(
            "insert into clips(id,kind,title,preview,copied_at,data,pinned,source,group_name) \
             values('file','file','t',?1,'2026-09-13T10:00:00Z',null,0,'App','work')",
            params![owned.to_string_lossy()],
        )
        .unwrap();

        assert_eq!(delete_group_rows(&db, "work").unwrap(), 2);
        assert!(!cached.exists(), "the cache file of a deleted image clip should go");
        assert!(owned.exists(), "a user file must never be deleted with its clip");

        let _ = std::fs::remove_file(&owned);
    }
}

#[cfg(test)]
mod storage_tests {
    use super::*;

    #[test]
    fn migrates_legacy_clip_table() {
        let db = Connection::open_in_memory().unwrap();
        db.execute("create table clips(id text primary key,kind text,title text,preview text,copied_at text,source text,group_name text)", []).unwrap();
        ensure_storage(&db);
        db.execute("insert into clips(id,kind,title,preview,copied_at,data,payload,pinned,source,group_name) values('1','text','title','body','now',null,'text/plain',0,'Code',null)", []).unwrap();
        assert_eq!(
            db.query_row("select preview from clips where id='1'", [], |r| r
                .get::<_, String>(0))
                .unwrap(),
            "body"
        );
    }
}
#[cfg(test)]
mod history_tests {
    use super::*;

    /// `ensure_storage` only ALTERs an existing table; production creates it in `setup()`.
    fn fresh_db() -> Connection {
        let db = Connection::open_in_memory().unwrap();
        db.execute(
            "create table if not exists clips(id text primary key,kind text,title text,preview text,\
             copied_at text,data text,payload text,pinned integer default 0,source text)",
            [],
        )
        .unwrap();
        ensure_storage(&db);
        db
    }

    fn seed() -> Connection {
        let db = fresh_db();
        let rows = [
            ("alpha", "", 0),
            ("beta", "work", 0),
            ("gamma", "work", 1),
            ("delta", "ideas", 0),
            ("eps", "", 1),
        ];
        for (i, (title, group, pinned)) in rows.iter().enumerate() {
            db.execute(
                "insert into clips(id,kind,title,preview,copied_at,pinned,source,group_name) \
                 values(?1,'text',?2,?3,?4,?5,'App',?6)",
                params![
                    format!("{i}"),
                    title,
                    format!("body {title}"),
                    format!("2026-09-13T10:0{i}:00Z"),
                    pinned,
                    if group.is_empty() {
                        None
                    } else {
                        Some(group.to_string())
                    }
                ],
            )
            .unwrap();
        }
        db
    }

    #[test]
    fn filters_by_group_pinned_and_query() {
        let db = seed();
        assert_eq!(query_history(&db, Some("work"), None, 10, 0).clips.len(), 2);
        assert_eq!(query_history(&db, Some("favorites"), None, 10, 0).clips.len(), 2);
        // "history" and an absent view are both unfiltered.
        assert_eq!(query_history(&db, Some("history"), None, 10, 0).clips.len(), 5);
        assert_eq!(query_history(&db, None, None, 10, 0).clips.len(), 5);
        assert_eq!(query_history(&db, None, Some("gamma"), 10, 0).clips.len(), 1);

        // The regression this guards: a group filter combined with a search. With mixed `?`/`?1`
        // placeholders the LIKE pattern bound to the group name instead, returning nothing.
        let both = query_history(&db, Some("work"), Some("gamma"), 10, 0);
        assert_eq!(both.clips.len(), 1, "group + query must not cross-bind parameters");
        assert_eq!(both.clips[0].title, "gamma");

        // A group filter must exclude clips from other groups.
        assert_eq!(query_history(&db, Some("ideas"), Some("gamma"), 10, 0).clips.len(), 0);
    }

    #[test]
    fn paginates_without_gaps_or_duplicates() {
        let db = seed();
        let p1 = query_history(&db, Some("history"), None, 2, 0);
        assert_eq!(p1.clips.len(), 2);
        assert!(p1.has_more);
        let p2 = query_history(&db, Some("history"), None, 2, 2);
        assert_eq!(p2.clips.len(), 2);
        assert!(p2.has_more);
        // Last page: exactly one row left, so has_more must be false.
        let p3 = query_history(&db, Some("history"), None, 2, 4);
        assert_eq!(p3.clips.len(), 1);
        assert!(!p3.has_more);

        let ids: Vec<&str> = p1
            .clips
            .iter()
            .chain(&p2.clips)
            .chain(&p3.clips)
            .map(|c| c.id.as_str())
            .collect();
        assert_eq!(ids.len(), 5, "paging must not lose or repeat rows");
        assert_eq!(
            ids.iter().collect::<std::collections::HashSet<_>>().len(),
            5
        );
        // Newest first.
        assert_eq!(p1.clips[0].title, "eps");
    }

    #[test]
    fn treats_like_metacharacters_literally() {
        let db = fresh_db();
        db.execute("insert into clips(id,kind,title,preview,copied_at,pinned,source) values('1','text','100% done','x','2026-09-13T10:00:00Z',0,'App')", []).unwrap();
        db.execute("insert into clips(id,kind,title,preview,copied_at,pinned,source) values('2','text','plain','y','2026-09-13T10:01:00Z',0,'App')", []).unwrap();
        // "100%" must match the literal text, which it only does if % is escaped.
        assert_eq!(query_history(&db, None, Some("100%"), 10, 0).clips.len(), 1);
        // A bare % finds the one row that literally contains "%". Were it left as a wildcard the
        // pattern would be "%%%" and match both rows instead.
        assert_eq!(query_history(&db, None, Some("%"), 10, 0).clips.len(), 1);
        // Nothing contains an underscore, so this must be empty; an unescaped "_" would match any
        // single character and return both rows.
        assert_eq!(query_history(&db, None, Some("_"), 10, 0).clips.len(), 0);
    }
}

/// Verifies the `copy_files` write path against the real Windows clipboard.
///
/// `#[ignore]`d because it clobbers the actual clipboard — run with
/// `cargo test -- --ignored file_list_round_trips`. This exists because arboard's file_list
/// writer is the only setter in the crate that never empties the clipboard (see the comment in
/// [`copy_files`]); if a future arboard upgrade fixes that, this test still holds.
#[cfg(all(test, windows))]
mod clipboard_tests {
    use super::*;

    #[test]
    #[ignore]
    fn file_list_round_trips_after_clear() {
        let dir = std::env::temp_dir();
        let a = dir.join("cliplet-roundtrip-a.txt");
        let b = dir.join("cliplet-roundtrip-b.txt");
        std::fs::write(&a, b"a").unwrap();
        std::fs::write(&b, b"b").unwrap();
        let paths = vec![a.clone(), b.clone()];

        // Deliberately mirrors copy_files, including the explicit clear.
        set_clipboard("test", |cb| {
            cb.clear()?;
            cb.set().file_list(&paths)
        })
        .expect("setting the file list should succeed");

        let mut cb = arboard::Clipboard::new().unwrap();
        let read = cb.get().file_list().expect("file list should read back");
        // Compare names rather than full paths: arboard resolves through to_final_path_wide,
        // which can normalise casing or follow a symlinked temp directory.
        let names: Vec<String> = read
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            names,
            vec!["cliplet-roundtrip-a.txt", "cliplet-roundtrip-b.txt"]
        );

        let _ = std::fs::remove_file(&a);
        let _ = std::fs::remove_file(&b);
    }
}
/// Panel window styles: keep it out of Alt+Tab and the taskbar, but let it take focus.
///
/// `WS_EX_TOOLWINDOW` is what hides the panel from Alt+Tab. `WS_EX_NOACTIVATE` is deliberately
/// *cleared* — while it was set, the panel could never be activated, so no keydown event ever
/// reached the webview and Esc/arrows/Enter/search were all dead. Clearing is done
/// subtractively so this stays correct if it ever runs on a window that had the style set.
#[cfg(windows)]
fn apply_panel_styles(w: &tauri::WebviewWindow) {
    use windows::Win32::UI::WindowsAndMessaging::{
        GetWindowLongPtrW, SetWindowLongPtrW, SetWindowPos, GWL_EXSTYLE, SWP_FRAMECHANGED,
        SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW,
    };
    if let Ok(h) = w.hwnd() {
        unsafe {
            let style = GetWindowLongPtrW(h, GWL_EXSTYLE);
            let next = (style | WS_EX_TOOLWINDOW.0 as isize) & !(WS_EX_NOACTIVATE.0 as isize);
            if next != style {
                let _ = SetWindowLongPtrW(h, GWL_EXSTYLE, next);
                // Extended-style changes do not take effect on a live window without a
                // frame-change notification.
                let _ = SetWindowPos(
                    h,
                    None,
                    0,
                    0,
                    0,
                    0,
                    SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
                );
            }
        }
    }
}

/// Bring the panel to the foreground so the webview actually receives keystrokes.
///
/// `WebviewWindow::set_focus` goes through `SetForegroundWindow`, which Windows' foreground lock
/// can silently refuse for a process that does not currently own the foreground. Reuse the
/// `AttachThreadInput` technique already proven in [`focus_target`] to satisfy the lock.
#[cfg(windows)]
fn focus_panel(w: &tauri::WebviewWindow) -> bool {
    use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentThreadId};
    use windows::Win32::UI::Input::KeyboardAndMouse::SetFocus;
    use windows::Win32::UI::WindowsAndMessaging::{
        BringWindowToTop, GetForegroundWindow, GetWindowThreadProcessId, SetForegroundWindow,
    };
    let Ok(h) = w.hwnd() else { return false };
    unsafe {
        let fg = GetForegroundWindow();
        let tid = GetWindowThreadProcessId(fg, None);
        let cur = GetCurrentThreadId();
        let attached = tid != 0 && tid != cur && AttachThreadInput(cur, tid, true).as_bool();
        let _ = BringWindowToTop(h);
        let ok = SetForegroundWindow(h).as_bool();
        let _ = SetFocus(Some(h));
        if attached {
            let _ = AttachThreadInput(cur, tid, false);
        }
        ok || GetForegroundWindow() == h
    }
}
/// Shell chrome that must never be recorded as a paste target.
///
/// This matters because `remember_target()` now runs on the tray paths too, and a tray click
/// leaves `Shell_TrayWnd` as the foreground window. It belongs to `explorer.exe`, so the
/// same-process guard below does not catch it — without this list we would record the taskbar
/// as the target and paste into nothing.
#[cfg(windows)]
fn is_usable_target(h: windows::Win32::Foundation::HWND) -> bool {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::UI::WindowsAndMessaging::IsWindow;
    const REJECT: [&str; 8] = [
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "NotifyIconOverflowWindow",
        "TopLevelWindowForOverflowXamlIsland",
        "Windows.UI.Core.CoreWindow",
        "Progman",
        "WorkerW",
        "TaskListThumbnailWnd",
    ];
    if h == HWND::default() {
        return false;
    }
    if !unsafe { IsWindow(Some(h)) }.as_bool() {
        return false;
    }
    let cls = class_name(h);
    !REJECT.iter().any(|r| cls.eq_ignore_ascii_case(r))
}

#[cfg(windows)]
fn remember_target() {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Threading::GetCurrentProcessId;
    use windows::Win32::UI::WindowsAndMessaging::{
        GetForegroundWindow, GetGUIThreadInfo, GetWindowThreadProcessId, GUITHREADINFO,
    };
    unsafe {
        let w = GetForegroundWindow();
        if w == HWND::default() {
            return;
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(w, Some(&mut pid));
        // Our own panel/settings: keep the previously recorded target rather than overwriting
        // it with ourselves.
        if pid == GetCurrentProcessId() || !is_usable_target(w) {
            return;
        }
        let tid = GetWindowThreadProcessId(w, None);
        let mut info = GUITHREADINFO {
            cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        let focus = if GetGUIThreadInfo(tid, &mut info).is_ok() && !info.hwndFocus.is_invalid() {
            info.hwndFocus
        } else {
            w
        };
        TARGET_WINDOW.store(w.0 as isize, Ordering::SeqCst);
        TARGET_FOCUS.store(focus.0 as isize, Ordering::SeqCst);
        TARGET_THREAD.store(tid, Ordering::SeqCst)
    }
}

/// Set while a paste is in flight so the tracker cannot retarget mid-paste.
static TRACKING_PAUSED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

#[cfg(windows)]
struct PauseTracking;

#[cfg(windows)]
impl PauseTracking {
    fn new() -> Self {
        TRACKING_PAUSED.store(true, Ordering::SeqCst);
        Self
    }
}

#[cfg(windows)]
impl Drop for PauseTracking {
    fn drop(&mut self) {
        TRACKING_PAUSED.store(false, Ordering::SeqCst);
    }
}

/// Keep the paste target pointed at the most recently used *external* window.
///
/// Recording the target only when the panel is summoned goes stale. If the user activates an input
/// in app A, summons the panel with Alt+V, then switches to app B and clicks a card, the recorded
/// target is still A — so the text lands in A even though the user is now working in B.
///
/// Polling rather than hooking the panel's blur is deliberate: `paste_to_target` hides the panel,
/// which fires a blur, and the window z-order then hands focus to some unrelated window — that
/// would overwrite the target with the wrong window right before the paste. Polling side-steps
/// that, and because [`remember_target`] ignores our own process it never mistakes the panel (or
/// the settings window) for the target, even while the panel holds focus.
#[cfg(windows)]
fn start_target_tracker() {
    std::thread::spawn(|| loop {
        if !TRACKING_PAUSED.load(Ordering::SeqCst) {
            remember_target();
        }
        // Well under the time it takes to move the pointer to a card and click it.
        std::thread::sleep(std::time::Duration::from_millis(400));
    });
}

/// Timestamp of the last panel show, used to ignore the focus change that a summon itself causes.
#[cfg(windows)]
static LAST_SHOW_MS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// True when the foreground window belongs to this process — i.e. our own settings window, which is
/// not "outside the app" and so must not dismiss the panel.
#[cfg(windows)]
fn foreground_is_ours() -> bool {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Threading::GetCurrentProcessId;
    use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};
    unsafe {
        let h = GetForegroundWindow();
        if h == HWND::default() {
            return false;
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(h, Some(&mut pid));
        pid == GetCurrentProcessId()
    }
}

/// Hide the panel once focus lands outside the app (another application, or the desktop).
///
/// Deferred by a short delay: the Focused(false) notification can arrive before Windows has
/// finished handing the foreground to the other window, so checking immediately can still see our
/// own window and wrongly decide focus never left. The `LAST_SHOW_MS` guard covers the opposite
/// case — the click that summons the panel (the tray icon is not our process) must not be mistaken
/// for a click away from it.
#[cfg(windows)]
fn dismiss_on_focus_loss(window: tauri::Window) {
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(70));
        if now_ms().saturating_sub(LAST_SHOW_MS.load(Ordering::SeqCst)) < 300 || foreground_is_ours() {
            return;
        }
        if window.is_visible().unwrap_or(false) {
            let _ = window.hide();
        }
    });
}

/// Single entry point for showing the panel, so every path records the paste target.
///
/// `remember_target()` reads `GetForegroundWindow()`, so it must run while the panel is still
/// hidden and before [`focus_panel`] steals focus.
#[cfg(windows)]
fn show_panel_window(app: &tauri::AppHandle, steal_focus: bool) {
    let Some(w) = app.get_webview_window("main") else {
        return;
    };
    remember_target();
    position_panel(&w);
    apply_panel_styles(&w);
    let _ = w.show();
    LAST_SHOW_MS.store(now_ms(), Ordering::SeqCst);
    // The page stays loaded while hidden, so the webview cannot tell on its own that it was just
    // revealed — this drives the "float up" entrance animation.
    let _ = app.emit("panel-shown", ());
    if steal_focus {
        focus_panel(&w);
    }
}

#[cfg(not(windows))]
fn show_panel_window(app: &tauri::AppHandle, steal_focus: bool) {
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.show();
        let _ = app.emit("panel-shown", ());
        if steal_focus {
            let _ = w.set_focus();
        }
    }
}

/// Hide the calling window and hand focus back to the app the user came from.
#[tauri::command]
fn hide_panel(window: tauri::WebviewWindow) -> Result<(), String> {
    let is_main = window.label() == "main";
    window.hide().map_err(|e| e.to_string())?;
    #[cfg(windows)]
    if is_main {
        // While we are still the foreground window, SetForegroundWindow(target) can be refused;
        // give the hide a moment to settle first.
        std::thread::sleep(std::time::Duration::from_millis(20));
        if let Err(error) = focus_target() {
            log::debug!("no focus to restore after hide: {error}");
        }
    }
    let _ = is_main;
    Ok(())
}

#[tauri::command]
fn show_panel(app: tauri::AppHandle) {
    show_panel_window(&app, true);
}

/// Height the panel's layout is designed for, in logical (96 dpi) pixels.
///
/// The webview lays the shell out in logical pixels, so this is a number that still has to travel
/// through the display's scale factor before it can be a window height. Handing the window a bare
/// constant instead reads it as physical pixels, which settles the panel at a different layout
/// height on every display: the 560 it used to be was 560 logical pixels on a 100% monitor, leaving
/// the shell floating in ~190px of empty space under its cards, and only 280 on a 200% one, where
/// the cards no longer fit at all. Mirrors the logical `main` window height in tauri.conf.json,
/// which covers the size the panel carries before `position_panel` ever runs.
#[cfg(windows)]
const PANEL_HEIGHT: f64 = 408.0;

#[cfg(windows)]
fn position_panel(w: &tauri::WebviewWindow) {
    use windows::Win32::Foundation::{HWND, POINT};
    use windows::Win32::Graphics::Gdi::{
        GetMonitorInfoW, MonitorFromPoint, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetCursorPos, IsWindow};
    unsafe {
        let target = HWND(TARGET_WINDOW.load(Ordering::SeqCst) as *mut core::ffi::c_void);
        // MonitorFromWindow needs a real window: with no usable target it fails, GetMonitorInfoW
        // then fails too, and the panel silently keeps the 1100px width from tauri.conf.json
        // instead of spanning the screen. That is exactly the state on the tray and
        // startup paths, so fall back to the monitor under the cursor.
        let monitor = if IsWindow(Some(target)).as_bool() {
            MonitorFromWindow(target, MONITOR_DEFAULTTONEAREST)
        } else {
            let mut cursor = POINT::default();
            if GetCursorPos(&mut cursor).is_ok() {
                MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST)
            } else {
                MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTONEAREST)
            }
        };
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(monitor, &mut info).as_bool() {
            let width = (info.rcMonitor.right - info.rcMonitor.left).max(1) as u32;
            let work_height = (info.rcWork.bottom - info.rcWork.top).max(1);
            // The panel is clamped to the work area rather than to a monitor, so a taskbar strip
            // cannot hide its bottom edge. Both figures here are physical, monitor coordinates.
            let height = (PANEL_HEIGHT * monitor_scale(monitor, w))
                .round()
                .clamp(1.0, work_height as f64) as u32;
            let (x, y) = (info.rcMonitor.left, info.rcWork.bottom - height as i32);
            // Move before sizing: anchoring the panel to the bottom of the work area means its
            // position needs the final height, while the size has to survive the dpi change Windows
            // sends when a window lands on a monitor that scales differently — that change carries
            // a suggested rect, a scaled copy of the old one, and a size set before it can lose to
            // it.
            let _ = w.set_position(tauri::Position::Physical(tauri::PhysicalPosition { x, y }));
            let _ = w.set_size(tauri::Size::Physical(tauri::PhysicalSize { width, height }));
            // Tauri sizes the CLIENT area (tauri-runtime-wry calls winit's set_inner_size) but
            // positions the OUTER rect. An undecorated-but-resizable window still carries a
            // resize frame, so positioning the outer rect flush to the monitor leaves the client
            // area inset by the frame: a few pixels of screen stay uncovered and the frame there
            // reads as a thin light line. Push the outer rect out by the frame offset instead —
            // measured now, while the window already sits on the monitor it is sized for.
            let (frame_left, frame_bottom) = frame_offsets(w).unwrap_or((0, 0));
            let _ = w.set_position(tauri::Position::Physical(tauri::PhysicalPosition {
                x: x - frame_left,
                y: y - frame_bottom,
            }));
        }
    }
}

/// Scale factor the given monitor draws at, `1.0` at 96 dpi — what turns [`PANEL_HEIGHT`] into the
/// pixels to ask that monitor for.
///
/// `GetDpiForMonitor` is deprecated in favour of `GetDpiForWindow`, which is exactly what cannot be
/// used here: the window still sits on whichever monitor last showed it, and that is the one scale
/// factor that must not decide the size of a panel about to be moved elsewhere.
#[cfg(windows)]
fn monitor_scale(
    monitor: windows::Win32::Graphics::Gdi::HMONITOR,
    w: &tauri::WebviewWindow,
) -> f64 {
    use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
    let (mut dpi_x, mut dpi_y) = (0u32, 0u32);
    let effective = unsafe { GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y) };
    if effective.is_ok() && dpi_x > 0 {
        return f64::from(dpi_x) / 96.0;
    }
    // A monitor that will not report its dpi leaves the window's own scale factor as the last word.
    w.scale_factor().unwrap_or(1.0)
}

/// Distance from the outer window rect to the client area, as `(left, bottom)`.
///
/// Only the edges the panel is anchored to matter: the panel sits flush to the monitor's left and
/// bottom, so the frame there is what must be compensated for; the right and top frames are
/// allowed to fall off-screen.
#[cfg(windows)]
fn frame_offsets(w: &tauri::WebviewWindow) -> Option<(i32, i32)> {
    use windows::Win32::Foundation::{POINT, RECT};
    use windows::Win32::Graphics::Gdi::ClientToScreen;
    use windows::Win32::UI::WindowsAndMessaging::{GetClientRect, GetWindowRect};
    let h = w.hwnd().ok()?;
    unsafe {
        let mut outer = RECT::default();
        let mut client = RECT::default();
        let mut origin = POINT { x: 0, y: 0 };
        GetWindowRect(h, &mut outer).ok()?;
        GetClientRect(h, &mut client).ok()?;
        // ClientToScreen maps the client's (0,0) into screen coordinates, which is what separates
        // the left/top frame from the right/bottom one.
        if !ClientToScreen(h, &mut origin).as_bool() {
            return None;
        }
        let client_height = client.bottom - client.top;
        let left = origin.x - outer.left;
        let top = origin.y - outer.top;
        let bottom = (outer.bottom - outer.top) - top - client_height;
        Some((left, bottom))
    }
}
#[cfg(windows)]
fn source_name() -> String {
    use std::path::Path;
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Threading::{
        OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_FORMAT,
        PROCESS_QUERY_LIMITED_INFORMATION,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};
    unsafe {
        let h = GetForegroundWindow();
        let mut pid = 0u32;
        GetWindowThreadProcessId(h, Some(&mut pid));
        if pid != 0 {
            if let Ok(process) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) {
                let mut b = [0u16; 512];
                let mut len = b.len() as u32;
                if QueryFullProcessImageNameW(
                    process,
                    PROCESS_NAME_FORMAT(0),
                    windows::core::PWSTR(b.as_mut_ptr()),
                    &mut len,
                )
                .is_ok()
                {
                    let _ = CloseHandle(process);
                    if let Some(name) =
                        Path::new(&String::from_utf16_lossy(&b[..len as usize])).file_stem()
                    {
                        return name.to_string_lossy().into_owned();
                    }
                }
                let _ = CloseHandle(process);
            }
        }
        "Unknown app".into()
    }
}
#[cfg(not(windows))]
fn source_name() -> String {
    "Clipboard".into()
}
#[derive(serde::Serialize, Clone)]
struct Clip {
    id: String,
    kind: String,
    title: String,
    preview: String,
    #[serde(rename = "time")]
    copied_at: String,
    data: Option<String>,
    payload: Option<String>,
    pinned: bool,
    source: String,
    #[serde(rename = "group")]
    group_name: Option<String>,
}
/// One page of history plus whether more rows remain.
///
/// The window renders only a page at a time instead of materialising the whole history, so
/// filtering has to happen in SQL: with paging, a client-side filter would only ever search the
/// rows already loaded, silently hiding older matches.
#[derive(serde::Serialize)]
struct ClipPage {
    clips: Vec<Clip>,
    has_more: bool,
}

const PAGE_DEFAULT: u32 = 60;
const PAGE_MAX: u32 = 200;

/// Run one page of the history query.
///
/// Split out of the command so it can be tested against an in-memory database — the SQL is built
/// dynamically and the placeholder handling is easy to get subtly wrong.
fn query_history(
    c: &Connection,
    view: Option<&str>,
    query: Option<&str>,
    limit: u32,
    offset: u32,
) -> ClipPage {
    use rusqlite::types::Value;
    let mut page = ClipPage {
        clips: Vec::new(),
        has_more: false,
    };
    let limit = limit.clamp(1, PAGE_MAX);

    let mut where_sql = String::from("1=1");
    // Every placeholder here is an unnumbered `?` on purpose. Mixing `?` with `?N` lets SQLite
    // bind an already-used index, so a group filter plus a search would silently compare the LIKE
    // pattern against the group name and return the wrong rows.
    let mut args: Vec<Value> = Vec::new();
    match view {
        Some("favorites") => where_sql.push_str(" and pinned != 0"),
        // "history" and anything unrecognised mean unfiltered; only a real group name filters.
        Some(name) if name != "history" && !name.is_empty() => {
            where_sql.push_str(" and group_name = ?");
            args.push(Value::Text(name.to_string()));
        }
        _ => {}
    }
    if let Some(raw) = query.map(str::trim).filter(|q| !q.is_empty()) {
        // Escape LIKE metacharacters so a literal % or _ in the search box stays literal.
        let escaped = raw
            .to_lowercase()
            .replace('\\', "\\\\")
            .replace('%', "\\%")
            .replace('_', "\\_");
        where_sql.push_str(
            " and (lower(title) like ? escape '\\' or lower(preview) like ? escape '\\' \
             or lower(source) like ? escape '\\')",
        );
        let like = Value::Text(format!("%{escaped}%"));
        args.push(like.clone());
        args.push(like.clone());
        args.push(like);
    }

    // Fetch one extra row to learn whether another page exists without a second COUNT query.
    let sql = format!(
        "select id,kind,title,preview,copied_at,data,payload,pinned,source,group_name \
         from clips where {where_sql} order by copied_at desc limit ? offset ?"
    );
    args.push(Value::Integer((limit + 1) as i64));
    args.push(Value::Integer(offset as i64));

    let Ok(mut stmt) = c.prepare(&sql) else {
        log::error!("failed to prepare history query");
        return page;
    };
    let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), |r| {
        Ok(Clip {
            id: r.get(0)?,
            kind: r.get(1)?,
            title: r.get(2)?,
            preview: r.get(3)?,
            copied_at: r.get(4)?,
            data: r.get(5)?,
            payload: r.get(6)?,
            pinned: r.get::<_, i64>(7).unwrap_or(0) != 0,
            source: r.get(8).unwrap_or_else(|_| "Unknown app".into()),
            group_name: r.get(9).unwrap_or(None),
        })
    });
    if let Ok(rows) = rows {
        let mut clips: Vec<Clip> = rows.filter_map(Result::ok).collect();
        page.has_more = clips.len() > limit as usize;
        clips.truncate(limit as usize);
        page.clips = clips;
    }
    page
}

#[tauri::command]
fn history(
    db: State<Db>,
    view: Option<String>,
    query: Option<String>,
    limit: Option<u32>,
    offset: Option<u32>,
) -> ClipPage {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    query_history(
        &c,
        view.as_deref(),
        query.as_deref(),
        limit.unwrap_or(PAGE_DEFAULT),
        offset.unwrap_or(0),
    )
}
#[tauri::command]
fn capture(db: State<Db>, app: tauri::AppHandle) -> Option<Clip> {
    let conn = db.0.lock().ok()?;
    ensure_storage(&conn);
    // Pruned before the recording check on purpose: pausing capture should not also pause expiry
    // cleanup.
    prune_expired(&conn);
    let recording: String = conn
        .query_row(
            "select value from settings where key='record_clipboard'",
            [],
            |r| r.get(0),
        )
        .unwrap_or_else(|_| "true".into());
    // Checked before reading the clipboard and before writing any image: the image is written to
    // disk before the row is inserted, so returning later would orphan a PNG in image-cache/ on
    // every single copy while recording is paused.
    if recording == "false" {
        return None;
    }
    let mut cb = arboard::Clipboard::new().ok()?;
    let image_dir = app.path().app_data_dir().ok()?.join("image-cache");
    let image_id = uuid::Uuid::new_v4().to_string();
    // File lists are checked before text on purpose: an Explorer copy puts CF_HDROP on the
    // clipboard and may also expose a text fallback, and reading text first is exactly what
    // silently turned every file copy into a text clip. Computed before the match so the `Get`
    // guard is released before the text/image arms borrow `cb` again.
    let file_paths = cb.get().file_list().unwrap_or_default();
    let (text, data, payload, kind, title) = if !file_paths.is_empty() {
        let names: Vec<String> = file_paths
            .iter()
            .map(|p| {
                p.file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| p.to_string_lossy().into_owned())
            })
            .collect();
        let title = if names.len() == 1 {
            names[0].clone()
        } else {
            format!("{} +{}", names[0], names.len() - 1)
        };
        let joined = file_paths
            .iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect::<Vec<_>>()
            .join("\n");
        // `data` stays NULL on purpose. clear_history() deletes every path it finds in `data`
        // for kind='image' rows, so keeping user paths out of that column makes it structurally
        // impossible for a future edit to that query to delete the user's real files. The paths
        // live in `preview` instead; the newline round-trip is safe because \n is illegal in
        // Windows filenames.
        (joined, None, Some("file/hdrop".into()), "file", title)
    } else {
        match cb.get_text() {
        Ok(text) if !text.trim().is_empty() => {
            let title = text
                .lines()
                .next()
                .unwrap_or("Text")
                .chars()
                .take(80)
                .collect();
            (text, None, Some("text/plain".into()), "text", title)
        }
        _ => {
            let image = cb.get_image().ok()?;
            let bytes = image.bytes.into_owned();
            let mut hasher = std::collections::hash_map::DefaultHasher::new();
            use std::hash::{Hash, Hasher};
            bytes.hash(&mut hasher);
            let rgba = image::RgbaImage::from_raw(image.width as u32, image.height as u32, bytes)?;
            let mut png = std::io::Cursor::new(Vec::new());
            image::DynamicImage::ImageRgba8(rgba)
                .write_to(&mut png, image::ImageFormat::Png)
                .ok()?;
            std::fs::create_dir_all(&image_dir).ok()?;
            let image_path = image_dir.join(format!("{image_id}.png"));
            std::fs::write(&image_path, png.into_inner()).ok()?;
            let marker = format!(
                "[image:{}x{}:{:x}]",
                image.width,
                image.height,
                hasher.finish()
            );
            (
                marker,
                Some(image_path.to_string_lossy().into_owned()),
                Some("image/png".into()),
                "image",
                "Image".into(),
            )
        }
        }
    };
    let previous: Option<String> = conn
        .query_row(
            "select preview from clips order by copied_at desc limit 1",
            [],
            |r| r.get(0),
        )
        .ok();
    if previous.as_deref() == Some(text.as_str()) {
        return None;
    }
    let kind = if kind == "text" && (text.starts_with("http://") || text.starts_with("https://")) {
        "link"
    } else {
        kind
    };
    let x = Clip {
        id: uuid::Uuid::new_v4().to_string(),
        kind: kind.into(),
        title,
        preview: text,
        copied_at: chrono::Utc::now().to_rfc3339(),
        data,
        payload,
        pinned: false,
        source: source_name(),
        group_name: None,
    };
    match conn.execute("insert into clips(id,kind,title,preview,copied_at,data,payload,pinned,source,group_name) values(?1,?2,?3,?4,?5,?6,?7,0,?8,?9)",params![x.id,x.kind,x.title,x.preview,x.copied_at,x.data,x.payload,x.source,x.group_name]) {
        Ok(_) => Some(x),
        Err(error) => { log::error!("failed to persist clipboard item: {error}"); None }
    }
}
/// Write to the clipboard with retries.
///
/// arboard opens the system clipboard exclusively for every operation and only retries
/// `OpenClipboard` 5 times 5ms apart, which is not enough to ride out a target app holding the
/// clipboard across a paste. A fresh handle per attempt is correct on Windows, where
/// `Clipboard::new()` is a stateless shim.
fn set_clipboard(
    what: &'static str,
    f: impl Fn(&mut arboard::Clipboard) -> Result<(), arboard::Error>,
) -> Result<(), String> {
    const ATTEMPTS: usize = 5;
    const RETRY_MS: u64 = 40;
    let mut last = String::new();
    for _ in 0..ATTEMPTS {
        let mut cb = match arboard::Clipboard::new() {
            Ok(cb) => cb,
            Err(error) => {
                last = error.to_string();
                std::thread::sleep(std::time::Duration::from_millis(RETRY_MS));
                continue;
            }
        };
        // Marked before the write: the listener runs on its own thread and can process
        // WM_CLIPBOARDUPDATE before this call returns.
        mark_self_write();
        match f(&mut cb) {
            Ok(()) => return Ok(()),
            Err(arboard::Error::ClipboardOccupied) => {
                last = "clipboard busy".into();
                std::thread::sleep(std::time::Duration::from_millis(RETRY_MS));
            }
            Err(error) => {
                SELF_WRITE.store(false, Ordering::SeqCst);
                return Err(format!("{what}: {error}"));
            }
        }
    }
    SELF_WRITE.store(false, Ordering::SeqCst);
    Err(format!("clipboard_busy: {what}: {last}"))
}

#[tauri::command]
fn copy_text(text: String) -> Result<(), String> {
    set_clipboard("text", |cb| cb.set_text(text.clone()))
}

#[tauri::command]
fn copy_image(path: String) -> Result<(), String> {
    let image = image::open(&path).map_err(|e| e.to_string())?.to_rgba8();
    let (width, height) = image.dimensions();
    let data = arboard::ImageData {
        width: width as usize,
        height: height as usize,
        bytes: std::borrow::Cow::Owned(image.into_raw()),
    };
    set_clipboard("image", move |cb| cb.set_image(data.clone()))
}

#[tauri::command]
fn copy_files(paths: Vec<String>) -> Result<(), String> {
    let wanted: Vec<std::path::PathBuf> = paths.iter().map(std::path::PathBuf::from).collect();
    // arboard's Windows writer runs each path through `to_final_path_wide`, which silently drops
    // anything it cannot open, so a clip whose files moved would otherwise paste an incomplete
    // set or fail with an opaque conversion error. Validate explicitly instead.
    let existing: Vec<std::path::PathBuf> = wanted.iter().filter(|p| p.exists()).cloned().collect();
    if existing.is_empty() {
        return Err("missing_files".into());
    }
    if existing.len() < wanted.len() {
        log::warn!(
            "copy_files: {} of {} paths no longer exist",
            wanted.len() - existing.len(),
            wanted.len()
        );
    }
    set_clipboard("files", |cb| {
        // arboard's file_list setter is the only writer in the crate that never empties the
        // clipboard first: `set().image()` calls `empty()` (windows.rs:716) and `set().text()`
        // goes through set_string, but `file_list()` (windows.rs:729) goes straight to
        // SetClipboardData. Verified against the real clipboard: without this clear the CF_HDROP
        // write still reports success, but everything previously on the clipboard stays there —
        // copying a file clip after a text clip left CF_UNICODETEXT in place, so pasting into a
        // text field inserted the *old* text instead of the paths.
        cb.clear()?;
        cb.set().file_list(&existing)
    })
}
#[cfg(windows)]
fn class_name(hwnd: windows::Win32::Foundation::HWND) -> String {
    use windows::Win32::UI::WindowsAndMessaging::GetClassNameW;
    let mut class = [0u16; 128];
    let n = unsafe { GetClassNameW(hwnd, &mut class) };
    String::from_utf16_lossy(&class[..n as usize])
}

#[cfg(windows)]
fn send_shortcut(modifiers: &[u16], key: u16) -> Result<(), String> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;
    let mut inputs = Vec::with_capacity(modifiers.len() * 2 + 2);
    for vk in modifiers {
        inputs.push(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(*vk),
                    wScan: 0,
                    dwFlags: KEYBD_EVENT_FLAGS(0),
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        });
    }
    inputs.push(INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(key),
                wScan: 0,
                dwFlags: KEYBD_EVENT_FLAGS(0),
                time: 0,
                dwExtraInfo: 0,
            },
        },
    });
    inputs.push(INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(key),
                wScan: 0,
                dwFlags: KEYEVENTF_KEYUP,
                time: 0,
                dwExtraInfo: 0,
            },
        },
    });
    for vk in modifiers.iter().rev() {
        inputs.push(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(*vk),
                    wScan: 0,
                    dwFlags: KEYEVENTF_KEYUP,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        });
    }
    let sent = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) };
    if sent as usize == inputs.len() {
        Ok(())
    } else if sent == 0 {
        // SendInput is subject to UIPI: nothing is inserted at all when the target runs
        // elevated, which is the one failure the user cannot fix by retrying.
        Err("input_blocked".into())
    } else {
        Err(format!("sendinput_partial {sent}/{}", inputs.len()))
    }
}

/// True while any modifier that could compose with the injected chord is physically held.
#[cfg(windows)]
fn modifiers_down() -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        GetAsyncKeyState, VK_CONTROL, VK_LWIN, VK_MENU, VK_RWIN, VK_SHIFT,
    };
    [VK_SHIFT.0, VK_CONTROL.0, VK_MENU.0, VK_LWIN.0, VK_RWIN.0]
        .iter()
        .any(|vk| (unsafe { GetAsyncKeyState(*vk as i32) } as u16 & 0x8000) != 0)
}

/// Wait until `window` is foreground and the hotkey's modifiers are released.
///
/// The panel is summoned with Alt+V, so in the common case Alt is still physically held when the
/// paste fires and the injected Ctrl+V silently becomes Ctrl+Alt+V — nothing happens. Poll until
/// two consecutive samples are ready, mirroring the macOS implementation that this port dropped
/// (docs/VERIFICATION.md:77: 每 50 ms 检查一次，连续两次确认，最多 2 秒).
#[cfg(windows)]
fn wait_for_paste_ready(window: windows::Win32::Foundation::HWND) -> Result<(), String> {
    use windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow;
    const TIMEOUT_MS: u64 = 2000;
    const POLL_MS: u64 = 25;
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(TIMEOUT_MS);
    let mut consecutive = 0u8;
    while std::time::Instant::now() < deadline {
        if unsafe { GetForegroundWindow() } == window && !modifiers_down() {
            consecutive += 1;
            if consecutive >= 2 {
                return Ok(());
            }
        } else {
            consecutive = 0;
        }
        std::thread::sleep(std::time::Duration::from_millis(POLL_MS));
    }
    Err(if modifiers_down() {
        "modifiers_held".into()
    } else {
        "target_not_foreground".into()
    })
}

/// Send the paste keystroke now. Callers are responsible for making the target foreground first
/// — see [`paste_to_target`], which owns the waiting.
#[cfg(windows)]
#[tauri::command]
fn direct_paste() -> Result<(), String> {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::UI::WindowsAndMessaging::{
        IsWindow, SendMessageW, SetForegroundWindow, WM_PASTE,
    };
    unsafe {
        let raw = TARGET_WINDOW.load(Ordering::SeqCst);
        if raw == 0 {
            return Err("no_target_window".into());
        }
        let window = HWND(raw as *mut core::ffi::c_void);
        let focus = HWND(TARGET_FOCUS.load(Ordering::SeqCst) as *mut core::ffi::c_void);
        if !IsWindow(Some(window)).as_bool() {
            return Err("target_gone".into());
        }
        // Re-assert; the caller already waited, so this is normally a no-op.
        let _ = SetForegroundWindow(window);
        let focused_class = class_name(focus).to_ascii_lowercase();
        let window_class = class_name(window).to_ascii_lowercase();
        if (focused_class == "edit" || focused_class.starts_with("richedit"))
            && IsWindow(Some(focus)).as_bool()
        {
            let _ = SendMessageW(focus, WM_PASTE, None, None);
            return Ok(());
        }
        if window_class.contains("cascadia_hosting_window_class")
            || window_class.contains("consolewindowclass")
            || window_class.contains("pseudoconsolewindow")
            || window_class.contains("mintty")
            || window_class.contains("putty")
        {
            send_shortcut(&[0x10], 0x2d)
        } else {
            send_shortcut(&[0x11], 0x56)
        }
    }
}
#[cfg(not(windows))]
#[tauri::command]
fn direct_paste() -> Result<(), String> {
    Ok(())
}
#[cfg(windows)]
#[tauri::command]
fn focus_target() -> Result<(), String> {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentThreadId};
    use windows::Win32::UI::Input::KeyboardAndMouse::SetFocus;
    use windows::Win32::UI::WindowsAndMessaging::SetForegroundWindow;
    unsafe {
        let w = HWND(TARGET_WINDOW.load(Ordering::SeqCst) as *mut core::ffi::c_void);
        let f = HWND(TARGET_FOCUS.load(Ordering::SeqCst) as *mut core::ffi::c_void);
        let tid = TARGET_THREAD.load(Ordering::SeqCst);
        let cur = GetCurrentThreadId();
        let _ = AttachThreadInput(cur, tid, true);
        if !SetForegroundWindow(w).as_bool() {
            let _ = AttachThreadInput(cur, tid, false);
            return Err("target unavailable".into());
        };
        let _ = SetFocus(Some(f));
        let _ = AttachThreadInput(cur, tid, false);
        Ok(())
    }
}
#[cfg(not(windows))]
#[tauri::command]
fn focus_target() -> Result<(), String> {
    Ok(())
}
#[tauri::command]
fn paste_to_target(app: tauri::AppHandle) -> Result<(), String> {
    #[cfg(windows)]
    {
        use windows::Win32::Foundation::HWND;
        use windows::Win32::UI::WindowsAndMessaging::IsWindow;
        // Freeze the target for the duration of the paste sequence.
        let _pause = PauseTracking::new();
        // Validate before hiding. The previous order hid the panel first and only then failed
        // with "no target window", so the panel vanished, nothing pasted, and the swallowed
        // error left no way to explain why. Failing first keeps the panel on screen so the
        // toast is actually visible.
        let raw = TARGET_WINDOW.load(Ordering::SeqCst);
        if raw == 0 {
            return Err("no_target_window".into());
        }
        let window = HWND(raw as *mut core::ffi::c_void);
        if !unsafe { IsWindow(Some(window)) }.as_bool() {
            return Err("target_gone".into());
        }
        if let Some(w) = app.get_webview_window("main") {
            w.hide().map_err(|e| e.to_string())?;
        }
        // Best effort: a refused SetForegroundWindow is survivable, because direct_paste
        // re-asserts it and the classic-edit path delivers WM_PASTE regardless.
        if let Err(error) = focus_target() {
            log::warn!("focus_target failed before paste: {error}");
        }
        wait_for_paste_ready(window)?;
        direct_paste()
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Ok(())
    }
}
#[tauri::command]
fn set_pinned(id: String, pinned: bool, db: State<Db>) -> Result<(), String> {
    db.0.lock()
        .unwrap()
        .execute(
            "update clips set pinned=?1 where id=?2",
            params![pinned as i64, id],
        )
        .map_err(|e| e.to_string())
        .map(|_| ())
}
/// Remove a single history entry.
///
/// Also deletes the cached PNG for an image clip, the same file-lifecycle rule the other deletion
/// paths follow — deleting only the row would leave the file in `image-cache/` forever. `data`
/// holds a cache path only for image rows (file clips keep their paths in `preview`), so this can
/// never touch a user's own file.
fn delete_clip_row(c: &Connection, id: &str) -> Result<usize, String> {
    let cached: Option<String> = c
        .query_row(
            "select data from clips where id=?1 and kind='image'",
            params![id],
            |r| r.get::<_, Option<String>>(0),
        )
        .unwrap_or(None);
    let removed = c
        .execute("delete from clips where id=?1", params![id])
        .map_err(|e| e.to_string())?;
    if removed > 0 {
        if let Some(path) = cached {
            let _ = std::fs::remove_file(path);
        }
    }
    Ok(removed)
}

#[tauri::command]
fn delete_clip(id: String, db: State<Db>) -> Result<(), String> {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    delete_clip_row(&c, &id).map(|_| ())
}

#[tauri::command]
fn clear_history(db: State<Db>, _app: tauri::AppHandle) -> Result<(), String> {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    let paths: Vec<String> = {
        let mut q = c
            .prepare("select data from clips where pinned=0 and kind='image'")
            .map_err(|e| e.to_string())?;
        let rows = q
            .query_map([], |r| r.get(0))
            .map_err(|e| e.to_string())?
            .filter_map(Result::ok)
            .collect();
        rows
    };
    c.execute("delete from clips where pinned=0", [])
        .map_err(|e| e.to_string())?;
    for path in paths {
        let _ = std::fs::remove_file(path);
    }
    Ok(())
}
#[tauri::command]
fn get_settings(db: State<Db>) -> HashMap<String, String> {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    let mut out = HashMap::new();
    if let Ok(mut stmt) = c.prepare("select key,value from settings") {
        if let Ok(rows) =
            stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        {
            for row in rows.flatten() {
                out.insert(row.0, row.1);
            }
        }
    }
    out
}
#[tauri::command]
fn set_setting(key: String, value: String, db: State<Db>) -> Result<(), String> {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    c.execute("insert into settings(key,value) values(?1,?2) on conflict(key) do update set value=excluded.value", params![key, value]).map_err(|e| e.to_string())?;
    // Shortening the window should take effect at once rather than waiting for the next copy.
    if key == "history_retention" {
        let pruned = prune_expired(&c);
        if pruned > 0 {
            log::info!("pruned {pruned} clips after a retention change");
        }
    }
    Ok(())
}
#[tauri::command]
fn set_clip_group(id: String, group: Option<String>, db: State<Db>) -> Result<(), String> {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    c.execute(
        "update clips set group_name=?1 where id=?2",
        params![group, id],
    )
    .map(|_| ())
    .map_err(|e| e.to_string())
}
/// Delete a group together with every clip filed under it — the destructive counterpart to
/// [`clear_clip_group`], which drops the grouping but keeps the clips in history.
///
/// Cached PNGs of the removed image clips go too, following the same file-lifecycle rule as the
/// other deletion paths. `data` holds a cache path only for image rows, so a user's own file is
/// never a candidate.
fn delete_group_rows(c: &Connection, group: &str) -> Result<usize, String> {
    let mut cached: Vec<String> = Vec::new();
    if let Ok(mut stmt) = c.prepare("select data from clips where group_name=?1 and kind='image'") {
        if let Ok(rows) = stmt.query_map(params![group], |r| r.get::<_, Option<String>>(0)) {
            cached = rows.filter_map(Result::ok).flatten().collect();
        }
    }
    let removed = c
        .execute("delete from clips where group_name=?1", params![group])
        .map_err(|e| e.to_string())?;
    for path in cached {
        let _ = std::fs::remove_file(path);
    }
    Ok(removed)
}

#[tauri::command]
fn delete_group_and_clips(group: String, db: State<Db>) -> Result<(), String> {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    let removed = delete_group_rows(&c, &group)?;
    log::info!("deleted group {group} along with {removed} clips");
    Ok(())
}

#[tauri::command]
fn clear_clip_group(group: String, db: State<Db>) -> Result<(), String> {
    let c = db.0.lock().unwrap();
    ensure_storage(&c);
    c.execute(
        "update clips set group_name=null where group_name=?1",
        params![group],
    )
    .map(|_| ())
    .map_err(|e| e.to_string())
}
#[tauri::command]
fn open_settings(app: tauri::AppHandle) -> Result<(), String> {
    let w = app
        .get_webview_window("settings")
        .ok_or_else(|| "settings window is not configured".to_string())?;
    // Capture the user's app before the settings window takes focus, so a later paste still has
    // a valid target (the settings window is our own process and would be ignored anyway).
    #[cfg(windows)]
    remember_target();
    w.show().map_err(|e| e.to_string())?;
    w.set_focus().map_err(|e| e.to_string())?;
    Ok(())
}
#[tauri::command]
fn update_tray_language(app: tauri::AppHandle, language: String) -> Result<(), String> {
    let tray = app
        .tray_by_id("main")
        .ok_or_else(|| "tray icon not found".to_string())?;
    let zh = language == "zh";
    let show = MenuItem::with_id(
        &app,
        "show",
        if zh { "显示 Cliplet" } else { "Show Cliplet" },
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    let settings = MenuItem::with_id(
        &app,
        "settings",
        if zh { "设置" } else { "Settings" },
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    let quit = MenuItem::with_id(
        &app,
        "quit",
        if zh { "退出" } else { "Quit" },
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    let inspect = MenuItem::with_id(
        &app,
        "inspect",
        if zh { "检查" } else { "Inspect" },
        true,
        None::<&str>,
    )
    .map_err(|e| e.to_string())?;
    let menu =
        Menu::with_items(&app, &[&show, &settings, &inspect, &quit]).map_err(|e| e.to_string())?;
    tray.set_menu(Some(menu)).map_err(|e| e.to_string())
}
#[tauri::command]
fn open_devtools(app: tauri::AppHandle) -> Result<(), String> {
    app.get_webview_window("main")
        .ok_or_else(|| "main window is unavailable".to_string())?
        .open_devtools();
    Ok(())
}
#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
  .on_window_event(|window, event| {
      if window.label() == "settings" {
          if let WindowEvent::CloseRequested { api, .. } = event {
              api.prevent_close();
              let _ = window.hide();
          }
      }
      // The panel losing focus normally means the user just activated another app, which is now
      // where a paste should go — retarget immediately instead of waiting for the next poll.
      // Skipped during a paste: that path hides the panel deliberately and hands focus to the
      // target itself, so recording there would pick up an unrelated window.
      #[cfg(windows)]
      if window.label() == "main" {
          if let WindowEvent::Focused(false) = event {
              if !TRACKING_PAUSED.load(Ordering::SeqCst) {
                  remember_target();
                  // Clicking anything outside the app dismisses the panel.
                  dismiss_on_focus_loss(window.clone());
              }
          }
      }
  })
  .on_page_load(|webview,payload|{if webview.label()=="main"&&matches!(payload.event(),PageLoadEvent::Finished){
    // Show without stealing focus: this also runs at login, where grabbing focus would be rude.
    // remember_target() still runs, so an immediate hotkey/tray paste has a target.
    show_panel_window(webview.app_handle(),false);
  }})
  .invoke_handler(tauri::generate_handler![history,capture,copy_text,copy_image,copy_files,focus_target,direct_paste,paste_to_target,set_pinned,clear_history,delete_clip,get_settings,set_setting,set_clip_group,clear_clip_group,delete_group_and_clips,open_settings,update_tray_language,open_devtools,show_panel,hide_panel,set_hotkey,read_hotkey,set_hotkey_recording,copy_sound])
  .plugin(tauri_plugin_global_shortcut::Builder::new().with_handler(|app,sc,e|{
   // Only the toggle hotkey is registered globally. Search focus is an in-app shortcut
   // (Cmd/Ctrl+F inside the panel), so it is deliberately not registered here — a global Ctrl+F
   // would steal Ctrl+F from every other application.
   if e.state()!=ShortcutState::Pressed||HOTKEY_RECORDING.load(Ordering::SeqCst)||!is_toggle_hotkey(sc){return}
   if let Some(w)=app.get_webview_window("main"){
    if w.is_visible().unwrap_or(false){let _=w.hide();}
    else{show_panel_window(app,true);}
   }
  }).build())
  .setup(|app|{let w=app.get_webview_window("main").unwrap();let _=w.set_decorations(false);let _=w.set_always_on_top(true);#[cfg(windows)]{position_panel(&w);apply_panel_styles(&w);}let path=app.path().app_data_dir()?.join("history.db");std::fs::create_dir_all(path.parent().unwrap())?;let c=Connection::open(path)?;c.execute("create table if not exists clips(id text primary key,kind text,title text,preview text,copied_at text,data text,payload text,pinned integer default 0,source text)",[])?;ensure_storage(&c);{let pruned=prune_expired(&c);if pruned>0{log::info!("pruned {pruned} expired clips at startup");}}let stored_hotkey:String=c.query_row("select value from settings where key='hotkey_toggle'",[],|r|r.get::<_,String>(0)).unwrap_or_else(|_|DEFAULT_TOGGLE_HOTKEY.to_string());app.manage(Db(Mutex::new(c)));#[cfg(windows)] start_clipboard_listener(app.handle().clone());#[cfg(windows)] start_target_tracker();let show=MenuItem::with_id(app,"show","显示 Cliplet / Show Cliplet",true,None::<&str>)?;let settings=MenuItem::with_id(app,"settings","设置 / Settings",true,None::<&str>)?;let quit=MenuItem::with_id(app,"quit","退出 / Quit",true,None::<&str>)?;let inspect=MenuItem::with_id(app,"inspect","检查 / Inspect",true,None::<&str>)?;let menu=Menu::with_items(app,&[&show,&settings,&inspect,&quit])?;TrayIconBuilder::with_id("main").icon(app.default_window_icon().unwrap().clone()).menu(&menu).on_menu_event(|app,event|match event.id.as_ref(){"show"=>{show_panel_window(app,true);},"settings"=>{if let Some(w)=app.get_webview_window("settings"){if let Err(e)=w.show(){log::error!("failed to show settings: {e}");}if let Err(e)=w.set_focus(){log::error!("failed to focus settings: {e}");}}else{log::error!("settings window is unavailable");}},"inspect"=>{if let Some(w)=app.get_webview_window("main"){w.open_devtools();}},"quit"=>app.exit(0),_=>{}}).on_tray_icon_event(|tray,event|{if let TrayIconEvent::Click{button:MouseButton::Left,button_state:MouseButtonState::Up,..}=event{show_panel_window(tray.app_handle(),true);}}).build(app)?;{
        // Restore the saved toggle hotkey; fall back to the default if it no longer parses or is
        // now owned by another application, so the panel is always reachable.
        let wanted=if stored_hotkey.trim().parse::<Shortcut>().is_ok(){stored_hotkey.trim().to_string()}else{DEFAULT_TOGGLE_HOTKEY.to_string()};
        match app.global_shortcut().register(wanted.as_str()){
            Ok(())=>set_configured_hotkey(wanted),
            Err(error)=>{
                log::warn!("failed to register saved hotkey {wanted}: {error}");
                if wanted!=DEFAULT_TOGGLE_HOTKEY{
                    match app.global_shortcut().register(DEFAULT_TOGGLE_HOTKEY){
                        Ok(())=>set_configured_hotkey(DEFAULT_TOGGLE_HOTKEY.to_string()),
                        Err(fallback)=>log::error!("failed to register fallback hotkey: {fallback}"),
                    }
                }
            }
        }
      }Ok(())})
  .run(tauri::generate_context!()).expect("error")
}
