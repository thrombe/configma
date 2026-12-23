use anyhow::{anyhow, Context, Result};
use clap::Subcommand;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use crate::config::Ctx;

#[derive(Subcommand, Debug, Clone)]
pub enum FlakeCommand {
    /// Remember a flake as a source of inputs
    Remember {
        /// Path to the flake directory (defaults to ".")
        #[arg(default_value = ".")]
        path: String,

        /// Choose a single input to remember using fzf
        #[arg(long, default_value_t = false)]
        one: bool,
    },
    /// Update an input from remembered sources or auto update via nix
    Update {
        /// Interactively pick an input to auto update via nix flake update
        #[arg(long, default_value_t = false)]
        auto: bool,
    },
}

#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct FlakeSource {
    pub path: String,
    pub inputs: Vec<String>,
}

#[derive(Serialize, Deserialize, Debug, Default, Clone)]
pub struct FlakeSourcesConfig {
    #[serde(default)]
    pub sources: Vec<FlakeSource>,
}

impl FlakeSourcesConfig {
    pub fn load(config_path: &Path) -> Result<Self> {
        if !config_path.exists() {
            return Ok(Self::default());
        }
        let content = fs::read_to_string(config_path)?;
        if content.trim().is_empty() {
            return Ok(Self::default());
        }
        let conf: Self = serde_json::from_str(&content)
            .context("Failed to parse flake-sources.json")?;
        Ok(conf)
    }

    pub fn save(&self, config_path: &Path) -> Result<()> {
        if let Some(parent) = config_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let content = serde_json::to_string_pretty(self)?;
        fs::write(config_path, content)?;
        Ok(())
    }
}

pub fn run(ctx: &Ctx, cmd: &FlakeCommand) -> Result<()> {
    let sources_json_path = ctx._config_dir.join("flake-sources.json");

    match cmd {
        FlakeCommand::Remember { path, one } => remember(path, *one, &sources_json_path),
        FlakeCommand::Update { auto } => update(*auto, &sources_json_path),
    }
}

fn run_fzf(items: &[String], prompt: &str) -> Result<String> {
    let mut child = Command::new("fzf")
        .arg(format!("--prompt={}", prompt))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .context("Failed to execute fzf. Please ensure fzf is installed and in your PATH.")?;

    {
        let stdin = child.stdin.as_mut().context("Failed to open stdin for fzf")?;
        for item in items {
            writeln!(stdin, "{}", item)?;
        }
    }

    let output = child.wait_with_output()?;
    if !output.status.success() {
        return Err(anyhow!("fzf prompt cancelled or failed"));
    }

    let selected = String::from_utf8(output.stdout)?
        .trim()
        .to_string();

    if selected.is_empty() {
        return Err(anyhow!("No selection made"));
    }

    Ok(selected)
}

fn get_root_inputs(lock_val: &Value) -> Vec<String> {
    lock_val
        .get("nodes")
        .and_then(|n| n.get("root"))
        .and_then(|r| r.get("inputs"))
        .and_then(|i| i.as_object())
        .map(|obj| obj.keys().cloned().collect())
        .unwrap_or_default()
}

fn format_flake_ref(node: &Value) -> String {
    let empty_obj = serde_json::Map::new();
    let original = node.get("original").and_then(|v| v.as_object()).unwrap_or(&empty_obj);
    let locked = node.get("locked").and_then(|v| v.as_object()).unwrap_or(&empty_obj);

    let flake_type = original
        .get("type")
        .or_else(|| locked.get("type"))
        .and_then(|v| v.as_str())
        .unwrap_or("unknown");

    match flake_type {
        "github" | "gitlab" | "sourcehut" | "git" => {
            let owner = original
                .get("owner")
                .or_else(|| locked.get("owner"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let repo = original
                .get("repo")
                .or_else(|| locked.get("repo"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let ref_str = original
                .get("ref")
                .or_else(|| locked.get("ref"))
                .and_then(|v| v.as_str());

            if owner.is_empty() && repo.is_empty() {
                format!("{}:unknown", flake_type)
            } else if let Some(r) = ref_str {
                format!("{}:{}/{}/{}", flake_type, owner, repo, r)
            } else {
                format!("{}:{}/{}", flake_type, owner, repo)
            }
        }
        "path" => {
            let path = original
                .get("path")
                .or_else(|| locked.get("path"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            format!("path:{}", path)
        }
        "indirect" => {
            let id = original
                .get("id")
                .or_else(|| locked.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            format!("flake:{}", id)
        }
        _ => {
            if let Some(url) = original.get("url").or_else(|| locked.get("url")).and_then(|v| v.as_str()) {
                url.to_string()
            } else {
                format!("{}:unknown", flake_type)
            }
        }
    }
}

fn remember(path_str: &str, one: bool, sources_json_path: &Path) -> Result<()> {
    let path = PathBuf::from(path_str);
    let canon_path = fs::canonicalize(&path)
        .with_context(|| format!("Failed to canonicalize path: {}", path_str))?;

    let lock_path = canon_path.join("flake.lock");
    if !lock_path.exists() {
        return Err(anyhow!("No flake.lock found at {}", lock_path.display()));
    }

    let lock_content = fs::read_to_string(&lock_path)?;
    let lock_val: Value = serde_json::from_str(&lock_content)
        .with_context(|| format!("Failed to parse JSON in {}", lock_path.display()))?;

    let root_inputs = get_root_inputs(&lock_val);
    if root_inputs.is_empty() {
        return Err(anyhow!("No root inputs found in {}", lock_path.display()));
    }

    let inputs_to_remember = if one {
        let chosen = run_fzf(&root_inputs, "Select input to remember > ")?;
        vec![chosen]
    } else {
        root_inputs
    };

    let mut sources_config = FlakeSourcesConfig::load(sources_json_path)?;
    let canon_str = canon_path.to_string_lossy().to_string();

    // Check if source already exists; if so, update inputs. Otherwise append at low priority.
    if let Some(existing) = sources_config.sources.iter_mut().find(|s| s.path == canon_str) {
        for inp in inputs_to_remember.iter() {
            if !existing.inputs.contains(inp) {
                existing.inputs.push(inp.clone());
            }
        }
    } else {
        sources_config.sources.push(FlakeSource {
            path: canon_str.clone(),
            inputs: inputs_to_remember.clone(),
        });
    }

    sources_config.save(sources_json_path)?;
    println!(
        "Remembered inputs {:?} from flake at {}",
        inputs_to_remember, canon_str
    );

    Ok(())
}

fn update(auto: bool, sources_json_path: &Path) -> Result<()> {
    let current_lock_path = PathBuf::from("flake.lock");
    if !current_lock_path.exists() {
        return Err(anyhow!("No flake.lock found in current directory"));
    }

    let lock_content = fs::read_to_string(&current_lock_path)?;
    let mut current_lock_val: Value = serde_json::from_str(&lock_content)
        .context("Failed to parse current flake.lock")?;

    let root_inputs = get_root_inputs(&current_lock_val);
    if root_inputs.is_empty() {
        return Err(anyhow!("No root inputs found in current flake.lock"));
    }

    let chosen_input = run_fzf(&root_inputs, "Select input to update > ")?;

    if auto {
        println!("Auto-updating input '{}' via nix flake update...", chosen_input);
        let status = Command::new("nix")
            .args(["flake", "update", &chosen_input])
            .status()
            .context("Failed to run `nix flake update`")?;

        if !status.success() {
            return Err(anyhow!("`nix flake update {}` failed", chosen_input));
        }

        println!("Successfully updated input '{}'", chosen_input);
        return Ok(());
    }

    // Standard update: list all saved inputs from flake-sources.json formatted as:
    // "nixpkgs github:nixos/nixpkgs/nixos-unstable /repo/path"
    let sources_config = FlakeSourcesConfig::load(sources_json_path)?;

    struct Candidate {
        source_path: String,
        source_input_name: String,
        source_lock: Value,
        source_node_key: String,
        display: String,
    }

    let mut candidates: Vec<Candidate> = Vec::new();

    for src in &sources_config.sources {
        let src_lock_path = Path::new(&src.path).join("flake.lock");
        if !src_lock_path.exists() {
            continue;
        }

        let src_lock_str = match fs::read_to_string(&src_lock_path) {
            Ok(s) => s,
            Err(_) => continue,
        };

        let src_lock_val: Value = match serde_json::from_str(&src_lock_str) {
            Ok(v) => v,
            Err(_) => continue,
        };

        let inputs_to_check = if src.inputs.is_empty() {
            get_root_inputs(&src_lock_val)
        } else {
            src.inputs.clone()
        };

        for inp_name in &inputs_to_check {
            let node_key = match src_lock_val
                .get("nodes")
                .and_then(|n| n.get("root"))
                .and_then(|r| r.get("inputs"))
                .and_then(|i| i.get(inp_name))
            {
                Some(Value::String(s)) => s.clone(),
                Some(Value::Array(arr)) => match arr.first() {
                    Some(Value::String(s)) => s.clone(),
                    _ => continue,
                },
                _ => continue,
            };

            if let Some(node) = src_lock_val.get("nodes").and_then(|n| n.get(&node_key)) {
                let ref_str = format_flake_ref(node);
                let display = format!("{} {} {}", inp_name, ref_str, src.path);

                candidates.push(Candidate {
                    source_path: src.path.clone(),
                    source_input_name: inp_name.clone(),
                    source_lock: src_lock_val.clone(),
                    source_node_key: node_key,
                    display,
                });
            }
        }
    }

    if candidates.is_empty() {
        return Err(anyhow!(
            "No saved sources found in flake-sources.json"
        ));
    }

    let displays: Vec<String> = candidates.iter().map(|c| c.display.clone()).collect();
    let selected_display = run_fzf(&displays, "Select saved input to copy > ")?;

    let selected_candidate = candidates
        .iter()
        .find(|c| c.display == selected_display)
        .ok_or_else(|| anyhow!("Failed to match selected candidate"))?;

    // Copy locked information from selected candidate into current_lock_val under chosen_input
    let target_node_key = match current_lock_val
        .get("nodes")
        .and_then(|n| n.get("root"))
        .and_then(|r| r.get("inputs"))
        .and_then(|i| i.get(&chosen_input))
    {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(arr)) => match arr.first() {
            Some(Value::String(s)) => s.clone(),
            _ => chosen_input.clone(),
        },
        _ => chosen_input.clone(),
    };

    let source_node = selected_candidate
        .source_lock
        .get("nodes")
        .and_then(|n| n.get(&selected_candidate.source_node_key))
        .ok_or_else(|| anyhow!("Source node key missing in source flake.lock"))?;

    let target_nodes = current_lock_val
        .get_mut("nodes")
        .and_then(|n| n.as_object_mut())
        .ok_or_else(|| anyhow!("Invalid nodes in target flake.lock"))?;

    // Copy node into target_nodes under target_node_key
    if let Some(target_node) = target_nodes.get_mut(&target_node_key) {
        if let Some(source_locked) = source_node.get("locked") {
            target_node["locked"] = source_locked.clone();
        }
        if let Some(source_orig) = source_node.get("original") {
            target_node["original"] = source_orig.clone();
        }
    } else {
        target_nodes.insert(target_node_key.clone(), source_node.clone());
    }

    // Recursively copy referenced child nodes if present
    copy_child_nodes(
        &selected_candidate.source_node_key,
        &selected_candidate.source_lock,
        target_nodes,
    );

    let updated_lock_str = serde_json::to_string_pretty(&current_lock_val)?;
    fs::write(&current_lock_path, updated_lock_str)?;

    println!(
        "Successfully updated input '{}' in flake.lock from {} ({})",
        chosen_input, selected_candidate.source_path, selected_candidate.source_input_name
    );

    Ok(())
}

fn copy_child_nodes(
    parent_node_key: &str,
    source_lock: &Value,
    target_nodes: &mut serde_json::Map<String, Value>,
) {
    if let Some(parent_node) = source_lock.get("nodes").and_then(|n| n.get(parent_node_key)) {
        if let Some(inputs) = parent_node.get("inputs").and_then(|i| i.as_object()) {
            for (_child_name, child_val) in inputs {
                let child_key = match child_val {
                    Value::String(s) => Some(s.as_str()),
                    Value::Array(arr) => arr.first().and_then(|v| v.as_str()),
                    _ => None,
                };
                if let Some(ckey) = child_key {
                    if let Some(cnode) = source_lock.get("nodes").and_then(|n| n.get(ckey)) {
                        target_nodes.insert(ckey.to_string(), cnode.clone());
                        copy_child_nodes(ckey, source_lock, target_nodes);
                    }
                }
            }
        }
    }
}
