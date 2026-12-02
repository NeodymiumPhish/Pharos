use serde::{Deserialize, Serialize};

/// One editor tab as it was left at the end of the last run.
///
/// A tab that has executed a query owns a `workspace_id`; its editor text,
/// variables and cursor live in the `workspaces` row as well, and the workspace
/// copy is the authoritative one on restore. The copies kept here let a draft
/// tab — one that never ran — come back too, and let a restore still show
/// something when the workspace row has been deleted.
///
/// `#[serde(rename_all = "camelCase")]`: the Swift decoder applies no key
/// strategy, so the JSON keys here are exactly the Swift property names.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionTab {
    /// Position in the tab bar, 0-based. Also the primary key of the row.
    pub tab_index: i64,
    pub workspace_id: Option<String>,
    pub name: String,
    /// True when the user named the tab, false when the name is the generated
    /// "Query <n>". Mirrors the same flag on a workspace row.
    #[serde(default)]
    pub name_is_custom: bool,
    pub connection_id: Option<String>,
    pub schema_name: Option<String>,
    #[serde(default)]
    pub sql: String,
    #[serde(default)]
    pub cursor_position: i64,
    pub variables_json: Option<String>,
    #[serde(default)]
    pub is_active: bool,
    /// The tab's query cards as JSON, written and read by Swift
    /// (`CardPersistence`); `sql` holds the same cards as text.
    #[serde(default)]
    pub cards_json: Option<String>,
    /// The file the tab was opened from.
    #[serde(default)]
    pub source_path: Option<String>,
    /// The saved query the tab was opened from.
    #[serde(default)]
    pub saved_query_id: Option<String>,
    /// JSON-encoded array of MCP app ids granted access to this tab.
    #[serde(default)]
    pub mcp_allowed_apps_json: Option<String>,
    /// Whether MCP access on this tab is locked to `schema_name`.
    #[serde(default = "default_true")]
    pub mcp_restrict_to_schema: bool,
}

fn default_true() -> bool {
    true
}

/// One main window: where it was on screen, and the tabs it held.
///
/// `window_id` groups a window's rows together and nothing outside the table
/// refers to it, so the app is free to mint a fresh one each run. `frame` is
/// `"x,y,w,h"`; one frame-autosave key could not serve N windows, so each
/// window's frame travels with its own rows.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionWindow {
    pub window_id: String,
    /// Position in the window order, 0-based.
    pub window_index: i64,
    pub frame: Option<String>,
    #[serde(default)]
    pub tabs: Vec<SessionTab>,
}

/// Every open window, ordered by `window_index`, each window's tabs ordered by
/// `tab_index`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct Session {
    #[serde(default)]
    pub windows: Vec<SessionWindow>,
}
