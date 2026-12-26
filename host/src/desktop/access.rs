//! Convert the semantic tree, never the paint list. AccessKit positions
//! address graphemes in text runs, while the editor uses UTF-8 byte offsets.
use super::{Bounds, Event, Snapshot};
use accesskit::{
    Action, ActionData, ActionRequest, Invalid, Live, Node, NodeId, Rect, Role,
    TextPosition, TextSelection, TreeId, TreeInfo, TreeUpdate,
};
use serde::Deserialize;
use unicode_segmentation::UnicodeSegmentation;

/// The snapshot leaves out anything null or false.
#[derive(Default, Deserialize)]
#[serde(default)]
pub(super) struct Item {
    pub id: u32,
    parent: Option<u32>,
    pub(super) role: String,
    name: String,
    description: Option<String>,
    pub value: Option<String>,
    pub(super) bounds: Bounds,
    pub(super) surface: bool,
    tab_index: i32,
    disabled: bool,
    invalid: bool,
    checked: bool,
    selected: bool,
    expanded: bool,
    pub read_only: bool,
    multiline: bool,
    pub secret: bool,
    toggle: bool,
    range: Option<Range>,
    collection: Option<Collection>,
    activatable: bool,
    /// Kept from the user by a modal layer, with everything inside it.
    inert: bool,
    /// Covers what comes before it.
    pub(super) raised: bool,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Collection {
    rows: usize,
    columns: usize,
    row: usize,
    column: usize,
    level: usize,
    position: usize,
    size: usize,
    branch: bool,
    sort: Option<String>,
    active: u32,
    controls: u32,
}

impl Collection {
    fn apply(&self, n: &mut Node, item: &Item, ui: &Snapshot) {
        if self.rows > 0 { n.set_row_count(self.rows); }
        if self.columns > 0 { n.set_column_count(self.columns); }
        if self.row > 0 { n.set_row_index(self.row - 1); }
        if self.column > 0 { n.set_column_index(self.column - 1); }
        if self.level > 0 { n.set_level(self.level - 1); }
        if self.position > 0 { n.set_position_in_set(self.position - 1); }
        if self.size > 0 && self.position == 0 { n.set_size_of_set(self.size); }
        if self.branch && item.role != "grid" {
            n.set_expanded(item.expanded);
            // A click on a row selects it. The button in it opens it.
            if !item.disabled && item.clickable() && item.role != "row" {
                n.add_action(if item.expanded { Action::Collapse } else { Action::Expand });
            }
        }
        if self.active != 0 && ui.item(self.active).is_some_and(|v| v.included(ui)) {
            n.set_active_descendant(node(self.active));
        }
        if self.controls != 0 && ui.item(self.controls).is_some_and(|v| v.included(ui)) {
            n.push_controlled(node(self.controls));
        }
        match self.sort.as_deref() {
            Some("ascending") => n.set_sort_direction(accesskit::SortDirection::Ascending),
            Some("descending") => n.set_sort_direction(accesskit::SortDirection::Descending),
            _ => {}
        }
    }
}

#[derive(Deserialize)]
struct Range {
    min: f64,
    max: f64,
    value: f64,
    step: f64,
    split: Option<Split>,
}

#[derive(Deserialize)]
struct Split { stacked: bool }

const ROOT: NodeId = NodeId(u64::MAX);
fn node(id: u32) -> NodeId { NodeId(u64::from(id)) }
fn run_id(id: u32, i: usize) -> NodeId {
    NodeId(1 << 63 | u64::from(id) << 31 | i as u64)
}

impl Bounds {
    fn rect(&self, scale: f64) -> Rect {
        Rect::new(
            f64::from(self.x) * scale,
            f64::from(self.y) * scale,
            f64::from(self.x + self.width) * scale,
            f64::from(self.y + self.height) * scale,
        )
    }
}

struct Run {
    start: usize,
    end: usize,
    lengths: Vec<u8>,
    words: Vec<u8>,
}

impl Run {
    fn at(start: usize) -> Self {
        Self { start, end: start, lengths: Vec::new(), words: Vec::new() }
    }
}

fn runs(text: &str) -> Vec<Run> {
    let mut result = vec![];
    let mut run = Run::at(0);
    let mut words = text.split_word_bound_indices().peekable();
    for (byte, cluster) in text.grapheme_indices(true) {
        let mut word = false;
        while words.next_if(|&(i, _)| i <= byte).is_some() { word = true; }
        // AccessKit encodes lengths and word indices in u8. A pathological
        // cluster larger than 255 bytes is split at scalar boundaries only.
        let mut rest = cluster;
        while !rest.is_empty() {
            if run.lengths.len() == 255 {
                let at = run.end;
                result.push(run);
                run = Run::at(at);
            }
            if word {
                run.words.push(run.lengths.len() as u8);
                word = false;
            }
            let len = rest.floor_char_boundary(usize::min(255, rest.len()));
            run.lengths.push(len as u8);
            rest = &rest[len..];
            run.end += len;
        }
        if cluster.ends_with('\n') {
            result.push(run);
            run = Run::at(byte + cluster.len());
        }
    }
    result.push(run);
    result
}

fn position(id: u32, runs: &[Run], byte: usize) -> TextPosition {
    let i = runs.partition_point(|r| r.start <= byte).saturating_sub(1);
    let r = &runs[i];
    let mut at = r.start;
    let character_index = r.lengths.iter().take_while(|&&n| {
        at += usize::from(n);
        at <= byte
    }).count();
    TextPosition { node: run_id(id, i), character_index }
}

fn byte(id: u32, runs: &[Run], pos: &TextPosition) -> Option<u32> {
    let index = pos.node.0.checked_sub(run_id(id, 0).0)? as usize;
    let r = runs.get(index)?;
    let offset = r.lengths.get(..pos.character_index)?.iter().map(|&n| usize::from(n)).sum::<usize>();
    (r.start + offset).try_into().ok()
}

impl Item {
    fn role(&self) -> Role {
        match self.role.as_str() {
            "textbox" if self.secret => Role::PasswordInput,
            "textbox" if self.multiline => Role::MultilineTextInput,
            "textbox" => Role::TextInput,
            "button" => Role::Button,
            "checkbox" => Role::CheckBox,
            "radio" => Role::RadioButton,
            "combobox" => Role::ComboBox,
            "listbox" => Role::ListBox,
            "option" => Role::ListBoxOption,
            "text" => Role::Label,
            "heading" => Role::Heading,
            "img" => Role::Image,
            "status" => Role::Status,
            "dialog" => Role::Dialog,
            "menu" => Role::Menu,
            "menuitem" => Role::MenuItem,
            "tab" => Role::Tab,
            "tablist" => Role::TabList,
            "grid" if self.collection.as_ref().is_some_and(|c| c.branch) => Role::TreeGrid,
            "grid" => Role::Grid,
            "rowgroup" => Role::RowGroup,
            "row" => Role::Row,
            "columnheader" => Role::ColumnHeader,
            "rowheader" => Role::RowHeader,
            "gridcell" => Role::GridCell,
            "tree" => Role::Tree,
            "treeitem" => Role::TreeItem,
            "list" => Role::List,
            "listitem" => Role::ListItem,
            "slider" => Role::Slider,
            "separator" => Role::Splitter,
            _ => Role::Group,
        }
    }

    fn included(&self, ui: &Snapshot) -> bool {
        let mut n = self;
        while let Some(parent) = n.parent.and_then(|id| ui.item(id)) { n = parent; }
        !n.inert
    }

    fn clickable(&self) -> bool {
        self.activatable || matches!(self.role.as_str(), "button" | "checkbox" | "radio" | "combobox" | "option" | "menuitem" | "tab")
    }
}

impl Snapshot {
    pub fn tree(&self, title: &str, scale: f64, size: (u32, u32)) -> TreeUpdate {
        let mut root = Node::new(Role::Window);
        root.set_label(title);
        root.set_bounds(Rect::new(0., 0., f64::from(size.0), f64::from(size.1)));
        let mut nodes = vec![];
        let mut focus = ROOT;
        for item in self.nodes.iter().filter(|n| n.included(self)) {
            let id = node(item.id);
            if self.focus == Some(item.id) { focus = id; }
            if item.parent.is_none() { root.push_child(id); }
            let mut n = Node::new(item.role());
            for child in self.nodes.iter().filter(|c| c.parent == Some(item.id)) {
                n.push_child(node(child.id));
            }
            let rect = item.bounds.rect(scale);
            n.set_bounds(rect);
            // The words of a label are its value.
            if item.role == "text" { n.set_value(item.name.as_str()); } else { n.set_label(item.name.as_str()); }
            if let Some(c) = &item.collection { c.apply(&mut n, item, self); }
            if let Some(desc) = &item.description { n.set_description(desc.as_str()); }
            if let Some(value) = item.value.as_ref().filter(|_| !item.secret) { n.set_value(value.as_str()); }
            if item.invalid { n.set_invalid(Invalid::True); }
            if item.read_only { n.set_read_only(); }
            if item.disabled {
                n.set_disabled();
            } else {
                if item.tab_index >= 0 || item.role == "option" {
                    n.add_action(Action::Focus);
                    n.add_action(Action::Blur);
                }
                if item.clickable() { n.add_action(Action::Click); }
            }
            match item.role.as_str() {
                "checkbox" | "radio" => n.set_toggled(item.checked.into()),
                "button" if item.toggle || item.selected => n.set_toggled(item.selected.into()),
                "tab" | "option" | "row" | "treeitem" => n.set_selected(item.selected),
                "combobox" => {
                    n.set_expanded(item.expanded);
                    if !item.disabled { n.add_action(if item.expanded { Action::Collapse } else { Action::Expand }); }
                }
                "dialog" if self.scope == Some(item.id) => n.set_modal(),
                "slider" | "separator" => if let Some(r) = &item.range {
                    if let Some(split) = &r.split {
                        n.set_orientation(if split.stacked { accesskit::Orientation::Horizontal } else { accesskit::Orientation::Vertical });
                    }
                    n.set_numeric_value(r.value);
                    n.set_min_numeric_value(r.min);
                    n.set_max_numeric_value(r.max);
                    n.set_numeric_value_step(r.step);
                    n.set_numeric_value_jump(10. * r.step);
                    if !item.disabled && !item.read_only {
                        n.add_action(Action::SetValue);
                        if r.value < r.max { n.add_action(Action::Increment); }
                        if r.value > r.min { n.add_action(Action::Decrement); }
                    }
                },
                "status" => n.set_live(Live::Polite),
                // Nothing about what was typed, not even its length.
                "textbox" if item.secret => if !item.disabled && !item.read_only { n.add_action(Action::SetValue); },
                "textbox" => {
                    if !item.disabled {
                        n.add_action(Action::SetTextSelection);
                        if !item.read_only {
                            n.add_action(Action::SetValue);
                            n.add_action(Action::ReplaceSelectedText);
                        }
                    }
                    let text = item.value.as_deref().unwrap_or_default();
                    let runs = runs(text);
                    let sel = self.selection.filter(|_| self.focus == Some(item.id)).unwrap_or_default();
                    n.set_text_selection(TextSelection {
                        anchor: position(item.id, &runs, sel.anchor),
                        focus: position(item.id, &runs, sel.caret),
                    });
                    for (i, run) in runs.into_iter().enumerate() {
                        let child = run_id(item.id, i);
                        let mut leaf = Node::new(Role::TextRun);
                        leaf.set_bounds(rect);
                        leaf.set_value(&text[run.start..run.end]);
                        leaf.set_character_lengths(run.lengths);
                        leaf.set_word_starts(run.words);
                        n.push_child(child);
                        nodes.push((child, leaf));
                    }
                }
                _ => {}
            }
            nodes.push((id, n));
        }
        nodes.push((ROOT, root));
        let mut tree = TreeInfo::new(ROOT);
        tree.toolkit_name = Some("Viewport".into());
        tree.toolkit_version = Some(env!("CARGO_PKG_VERSION").into());
        TreeUpdate { nodes, tree: Some(tree), tree_id: TreeId::ROOT, focus }
    }

    /// Translate supported accessibility requests into the same events as
    /// the keyboard, pointer and native text-input paths.
    pub fn action<'a>(&self, req: &'a ActionRequest) -> Option<Vec<Event<'a>>> {
        if req.target_tree != TreeId::ROOT { return None; }
        let target: u32 = req.target_node.0.try_into().ok()?;
        let n = self.item(target)?;
        if n.disabled || !n.included(self) { return None; }
        let mut events = vec![];
        let event = |kind| Event { target, ..Event::new(kind) };
        match (&req.action, &req.data) {
            (Action::Click, _) if n.clickable() => events.push(event("click")),
            (Action::Expand | Action::Collapse, _) if n.collection.as_ref().is_some_and(|c| c.branch)
                && n.role != "row" && n.clickable() && (req.action == Action::Expand) != n.expanded => events.push(event("click")),
            (Action::Expand, _) if n.role == "combobox" && !n.expanded => events.push(event("click")),
            (Action::Collapse, _) if n.role == "combobox" && n.expanded => events.push(Event { text: "Escape", ..event("key") }),
            (Action::Focus | Action::ScrollIntoView, _) => events.push(event("focus")),
            (Action::Blur, _) if self.focus == Some(target) => events.push(event("blur")),
            _ if n.range.is_some() && !n.read_only => {
                let range = n.range.as_ref()?;
                let value = match (&req.action, &req.data) {
                    (Action::Increment, _) => range.value + range.step,
                    (Action::Decrement, _) => range.value - range.step,
                    (Action::SetValue, Some(ActionData::NumericValue(v))) => *v,
                    _ => return None,
                };
                if !value.is_finite() { return None; }
                events.push(Event { x: value.clamp(range.min, range.max) as f32, ..event("adjust") });
            }
            _ if n.role != "textbox" => return None,
            _ => {
                if self.focus != Some(target) { events.push(event("focus")); }
                match (&req.action, &req.data) {
                    (Action::SetValue, Some(ActionData::Value(s))) if !n.read_only => {
                        let len = s.len().try_into().ok()?;
                        events.push(Event { text: s, a: len, b: len, ..event("replace") });
                    }
                    (Action::ReplaceSelectedText, Some(ActionData::Value(s))) if !n.read_only => {
                        events.push(Event { text: s, ..event("paste") });
                    }
                    (Action::SetTextSelection, Some(ActionData::SetTextSelection(sel))) => {
                        let runs = runs(n.value.as_deref()?);
                        let a = byte(target, &runs, &sel.anchor)?;
                        let b = byte(target, &runs, &sel.focus)?;
                        events.push(Event { a, b, ..event("select") });
                    }
                    _ => return None,
                }
            }
        }
        Some(events)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accesskit_offsets_are_graphemes_and_round_trip_over_run_boundaries() {
        let text = format!("a\u{301}🌱\n{}\n", "b".repeat(260));
        let runs = runs(&text);
        assert_eq!(runs[0].lengths, [3, 4, 1]);
        assert_eq!(runs.len(), 4);
        for offset in text.grapheme_indices(true).map(|(i, _)| i).chain([text.len()]) {
            let pos = position(42, &runs, offset);
            assert_eq!(byte(42, &runs, &pos), Some(offset as u32));
            assert_eq!(byte(41, &runs, &pos), None);
        }
    }
}
