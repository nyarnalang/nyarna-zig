//! Starts the Nyarna language server (`nyarna lsp`), with `nyarna` from PATH.
//!
//! If `lsp.nyarna.binary.path` is set in Zed's settings, Zed starts that
//! binary itself without asking this extension, with the arguments given in
//! `lsp.nyarna.binary.arguments` (none by default, so they must include
//! `lsp`).

use zed_extension_api::{self as zed, settings::LspSettings};

struct Nyarna;

impl zed::Extension for Nyarna {
    fn new() -> Self {
        Nyarna
    }

    fn language_server_command(
        &mut self,
        language_server_id: &zed::LanguageServerId,
        worktree: &zed::Worktree,
    ) -> zed::Result<zed::Command> {
        let command = worktree.which("nyarna").ok_or(
            "nyarna not found in PATH. Alternatively, set lsp.nyarna.binary.path \
             and lsp.nyarna.binary.arguments = [\"lsp\"]",
        )?;
        let args = LspSettings::for_worktree(language_server_id.as_ref(), worktree)
            .ok()
            .and_then(|settings| settings.binary)
            .and_then(|binary| binary.arguments)
            .unwrap_or_else(|| vec!["lsp".into()]);
        Ok(zed::Command {
            command,
            args,
            env: worktree.shell_env(),
        })
    }
}

zed::register_extension!(Nyarna);
