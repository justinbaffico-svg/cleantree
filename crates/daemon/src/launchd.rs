//! User LaunchAgent registration for cleantreed.

use crate::{Paths, home_dir};
use anyhow::{Context, ensure};
use serde::Serialize;
use std::{
    ffi::OsStr,
    fs::{self, OpenOptions},
    io::{ErrorKind, Write},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    process::{Command, Output},
};

const LABEL: &str = "io.cleantree.daemon";

#[derive(Debug, Serialize)]
pub struct Status {
    pub label: &'static str,
    pub plist_path: PathBuf,
    pub installed: bool,
    pub loaded: bool,
    pub details: String,
}

pub fn plist(program: &Path, prefix: &[&str], paths: &Paths) -> anyhow::Result<String> {
    ensure!(
        program.is_absolute(),
        "LaunchAgent executable must be an absolute path"
    );
    let mut args = vec![program.as_os_str()];
    args.extend(prefix.iter().map(OsStr::new));
    args.extend([
        OsStr::new("--data-dir"),
        paths.data_dir.as_os_str(),
        OsStr::new("--socket"),
        paths.socket.as_os_str(),
    ]);
    let mut arguments = String::new();
    for arg in args {
        let arg = arg
            .to_str()
            .context("LaunchAgent arguments must be UTF-8")?;
        ensure!(
            arg.chars().all(valid_xml_char),
            "LaunchAgent argument contains a character forbidden in XML"
        );
        let escaped = arg
            .replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;")
            .replace('\r', "&#13;");
        arguments.push_str(&format!("    <string>{escaped}</string>\n"));
    }
    Ok(format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>{LABEL}</string>
  <key>ProgramArguments</key>
  <array>
{arguments}  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>Umask</key>
  <integer>63</integer>
</dict>
</plist>
"#
    ))
}

fn valid_xml_char(value: char) -> bool {
    matches!(value, '\u{9}' | '\u{a}' | '\u{d}' | '\u{20}'..='\u{d7ff}' | '\u{e000}'..='\u{fffd}' | '\u{10000}'..='\u{10ffff}')
}

fn path() -> anyhow::Result<PathBuf> {
    Ok(home_dir()?
        .join("Library/LaunchAgents")
        .join(format!("{LABEL}.plist")))
}

fn domain() -> String {
    // SAFETY: geteuid takes no arguments and returns the process's effective UID.
    format!("gui/{}", unsafe { libc::geteuid() })
}

fn service() -> String {
    format!("{}/{LABEL}", domain())
}

fn launchctl(args: &[&OsStr]) -> anyhow::Result<Output> {
    ensure!(cfg!(target_os = "macos"), "LaunchAgents require macOS");
    Ok(Command::new("/bin/launchctl")
        .args(args)
        .env("LC_ALL", "C")
        .output()?)
}

fn require_success(output: Output) -> anyhow::Result<()> {
    ensure!(
        output.status.success(),
        "launchctl {}: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(())
}

pub fn status() -> anyhow::Result<Status> {
    let path = path()?;
    let loaded = launchctl(&[OsStr::new("print"), OsStr::new(&service())])?;
    Ok(Status {
        label: LABEL,
        installed: path.try_exists()?,
        plist_path: path,
        loaded: loaded.status.success(),
        details: String::from_utf8_lossy(&loaded.stderr).trim().to_owned(),
    })
}

pub fn install(program: &Path, prefix: &[&str], paths: &Paths) -> anyhow::Result<Status> {
    ensure!(cfg!(target_os = "macos"), "LaunchAgents require macOS");
    let path = path()?;
    let xml = plist(program, prefix, paths)?;
    fs::create_dir_all(path.parent().context("Missing LaunchAgents directory")?)?;
    let created = match OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path)
    {
        Ok(mut file) => {
            if let Err(error) = file
                .write_all(xml.as_bytes())
                .and_then(|()| file.sync_all())
            {
                let _ = fs::remove_file(&path);
                return Err(error.into());
            }
            true
        }
        Err(error) if error.kind() == ErrorKind::AlreadyExists => {
            ensure!(
                fs::symlink_metadata(&path)?.is_file() && fs::read(&path)? == xml.as_bytes(),
                "{} is already installed with different settings",
                path.display()
            );
            false
        }
        Err(error) => return Err(error.into()),
    };
    if !created && status()?.loaded {
        return status();
    }
    let result = launchctl(&[
        OsStr::new("bootstrap"),
        OsStr::new(&domain()),
        path.as_os_str(),
    ])
    .and_then(require_success);
    if result.is_err() && created {
        let _ = fs::remove_file(&path);
    }
    result?;
    status()
}

pub fn uninstall() -> anyhow::Result<Status> {
    let current = status()?;
    if current.loaded {
        require_success(launchctl(&[OsStr::new("bootout"), OsStr::new(&service())])?)?;
    }
    if current.installed {
        ensure!(
            fs::symlink_metadata(&current.plist_path)?.is_file(),
            "Expected a regular LaunchAgent plist"
        );
        fs::remove_file(current.plist_path)?;
    }
    status()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg(target_os = "macos")]
    fn plist_is_valid_and_preserves_argument_boundaries() -> anyhow::Result<()> {
        let temp = tempfile::tempdir()?;
        let paths = Paths {
            data_dir: temp.path().join("data & <cache>"),
            socket: temp.path().join("daemon.sock"),
        };
        let xml = plist(
            Path::new("/Applications/CleanTree Client"),
            &["daemon", "run"],
            &paths,
        )?;
        assert!(xml.contains("<string>/Applications/CleanTree Client</string>"));
        assert!(xml.contains("<string>daemon</string>\n    <string>run</string>"));
        assert!(xml.contains("data &amp; &lt;cache&gt;"));
        let file = temp.path().join("agent.plist");
        fs::write(&file, xml)?;
        let check = Command::new("/usr/bin/plutil")
            .args(["-lint", "--"])
            .arg(file)
            .output()?;
        assert!(
            check.status.success(),
            "{}",
            String::from_utf8_lossy(&check.stdout)
        );
        Ok(())
    }
}
