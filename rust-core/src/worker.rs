//! Adapter for the isolated ASR worker. All meeting AI runs in Rust instead.
//!
//! A worker gets its own process group. SIGTERM/SIGINT, a closed UI pipe, and
//! error paths terminate the entire group, including ffmpeg/uv descendants.

use anyhow::{anyhow, bail, Result};
use crate::application::speech_launch::{RuntimeGuard, SpeechLaunch};
use serde_json::{json, Value};
use std::ffi::OsString;
use std::io::{self, Read, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use after_process_runtime::ProcessTree;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const MAX_LINE_BYTES: usize = 16 * 1024;
const VOICE_FAILURE: &str = "Не удалось сравнить голоса. Проверьте локальные модели и повторите попытку.";
const VOICE_CHANGED: &str = "Серия или записи изменились. Запустите сравнение голосов заново.";
// Closed list shared with backend/voice_compare.py. Never echo Python diagnostics.
const VOICE_MESSAGES: [&str; 3] = [
    "Данные встречи изменились или недоступны. Повторите сравнение голосов.",
    "Для сравнения голосов нужен исходный звук обеих встреч в формате WAV.",
    "Локальная модель сравнения голосов недоступна. Проверьте модели в настройках.",
];
const TERMINATE_GRACE: Duration = Duration::from_secs(2);
static CANCEL_SIGNAL: AtomicI32 = AtomicI32::new(0);
// Signal dispositions belong to the process, rather than an individual thread.
static WORKER_LOCK: Mutex<()> = Mutex::new(());

#[derive(Debug)]
struct ReportedWorkerError;

impl std::fmt::Display for ReportedWorkerError {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        output.write_str("Обработка не завершена.")
    }
}

impl std::error::Error for ReportedWorkerError {}

/// Avoid replacing a detailed worker error event with a second generic event.
pub fn error_was_reported(error: &anyhow::Error) -> bool {
    error.is::<ReportedWorkerError>()
}

#[derive(Debug)]
struct WorkerSpec {
    executable: PathBuf,
    arguments: Vec<OsString>,
    forwards_plain_progress: bool,
    accepts_speech_key: bool,
    guard: Option<Box<dyn RuntimeGuard>>,
    contained: bool,
    settings: Option<crate::application::speech_launch::SpeechSettings>,
}

/// Run only an audio/model command. Cloud/local LLM commands are deliberately
/// absent from the allowlist. Only explicitly selected cloud ASR may receive
/// its dedicated speech credential; all text-provider secrets are removed.
pub fn run_worker(
    root: &Path,
    backend: &Path,
    command: &str,
    meeting: Option<&Path>,
    speakers: u32,
    diarization: bool,
) -> Result<()> {
    let settings = crate::infrastructure::speech_settings::capture(root)?;
    run_worker_selected(root, backend, command, meeting, speakers, diarization, settings)
}

pub(crate) fn run_worker_selected(
    root: &Path,
    backend: &Path,
    command: &str,
    meeting: Option<&Path>,
    speakers: u32,
    diarization: bool,
    settings: crate::application::speech_launch::SpeechSettings,
) -> Result<()> {
    run_worker_in_scope(root, backend, command, meeting, speakers, diarization, settings, false)
}

pub(crate) fn run_worker_in_scope(
    root: &Path, backend: &Path, command: &str, meeting: Option<&Path>,
    speakers: u32, diarization: bool,
    settings: crate::application::speech_launch::SpeechSettings, contained: bool,
) -> Result<()> {
    let request = worker_request(root, backend, command, meeting, speakers, diarization, settings)?;
    let spec = prepare_worker(root, backend, request, contained)?;
    let output = if command == "check-local" { OutputMode::SpeechCheck } else { OutputMode::Forward };
    run_with_completion(root, spec, output).map(drop)
}

fn prepare_worker(root: &Path, backend: &Path, request: WorkerRequest, contained: bool) -> Result<WorkerSpec> {
    if !backend.join("engine.py").is_file() {
        bail!("В приложении отсутствует модуль распознавания. Повторите установку приложения.");
    }
    let mut launch = crate::platform::speech_launch(root)?;
    if let Some(model) = crate::asr_model::selected_guard(root, &request.settings)? {
        let mut guards = vec![model];
        if let Some(runtime) = launch.guard.take() {
            guards.insert(0, runtime);
        }
        launch.guard = Some(Box::new(
            crate::application::speech_launch::RuntimeGuards(guards),
        ));
    }
    let mut spec = request.with_launch(launch);
    spec.contained = contained;
    if !spec.executable.is_file() {
        bail!("В приложении отсутствует движок распознавания. Повторите установку приложения.");
    }
    Ok(spec)
}

/// This command never reads the ambient speech settings. Only the local
/// comparison inputs cross into Python, never the series or a person's name.
fn comparison_request(root: &Path, backend: &Path, target: &Path, plan: &Value) -> Result<WorkerRequest> {
    let projected = json!({"voiceComparison": {
        "referenceID": plan["referenceID"],
        "referenceSpeaker": plan["referenceSpeaker"],
        "referenceSHA256": plan["referenceSHA256"],
        "targetSHA256": plan["targetSHA256"],
    }});
    let settings = crate::application::speech_launch::SpeechSettings::parse(&serde_json::to_vec(&projected)?)?;
    Ok(WorkerRequest {
        arguments: vec![
            backend.join("engine.py").into_os_string(), "voice-compare".into(),
            "--root".into(), root.as_os_str().to_owned(),
            "--meeting".into(), target.as_os_str().to_owned(),
        ],
        accepts_speech_key: false,
        settings,
    })
}

pub fn compare_voices(root: &Path, backend: &Path, meeting_id: &str) -> Result<Value> {
    validate_paths(root, backend)?;
    let target = crate::storage::meeting_directory(root, meeting_id)?;
    let plan = crate::notes::voice_comparison(root, meeting_id)?;
    let request = comparison_request(root, backend, &target, &plan)?;
    let spec = prepare_worker(root, backend, request, false)?;
    let speaker = run_with_completion(root, spec, OutputMode::VoiceComparison)?;
    comparison_result(root, meeting_id, &plan, speaker.as_deref())
}

fn comparison_result(root: &Path, meeting_id: &str, plan: &Value, speaker: Option<&str>) -> Result<Value> {
    // Both positive and inconclusive results expire if either recording,
    // the chosen reference, or the user's series settings changed. Check
    // eligibility and the current plan under the same workspace/meeting locks.
    let (current, eligible) = match speaker {
        Some(key) => crate::notes::voice_comparison_for_speaker(root, meeting_id, key)?,
        None => (crate::notes::voice_comparison(root, meeting_id)?, false),
    };
    anyhow::ensure!(&current == plan, VOICE_CHANGED);
    // The strongest match might already have a name. Do not substitute a runner-up.
    let voice_match = if eligible { speaker } else { None };
    Ok(json!({"voiceMatch": voice_match, "voiceComparison": plan}))
}

/// Explicit offline preflight shares runtime/model guards and process cleanup
/// with inference, while projecting unrelated settings/credentials out first.
pub fn check_local(root: &Path, backend: &Path) -> Result<Value> {
    run_worker(root, backend, "check-local", None, 0, false)?;
    Ok(json!({"localInferenceVerified":true,"mediaVerified":true,"diarizationVerified":false}))
}

/// Install the private Python runtime and ASR dependencies, without a shell
/// command string, shell profile changes, or passing any API key to the script.
pub fn install_runtime(root: &Path, backend: &Path) -> Result<()> {
    validate_paths(root, backend)?;
    let launch = crate::platform::speech_setup(root, backend)?;
    let spec = WorkerSpec { executable: launch.executable, arguments: launch.arguments, guard: launch.guard, forwards_plain_progress: true, accepts_speech_key: false, settings: None, contained: false };
    if !backend.join("setup.sh").is_file() {
        bail!("В приложении отсутствует установщик моделей. Повторите установку приложения.");
    }
    run(root, spec)
}

fn validate_paths(root: &Path, backend: &Path) -> Result<()> {
    if !root.is_absolute() || !backend.is_absolute() {
        bail!("Папки данных и модуля распознавания должны иметь абсолютные пути.");
    }
    Ok(())
}

fn worker_request(
    root: &Path,
    backend: &Path,
    command: &str,
    meeting: Option<&Path>,
    speakers: u32,
    diarization: bool,
    settings: crate::application::speech_launch::SpeechSettings,
) -> Result<WorkerRequest> {
    validate_paths(root, backend)?;
    if !matches!(command, "check-local" | "prepare" | "transcribe" | "diarize" | "finalize" | "install-local") {
        bail!("Неизвестная команда модуля распознавания.");
    }
    let settings = if command == "check-local" {
        let selected = crate::domain::speech_settings::local_snapshot(settings.value())?;
        crate::application::speech_launch::SpeechSettings::parse(&serde_json::to_vec(&selected)?)?
    } else { settings };
    let needs_meeting = matches!(command, "transcribe" | "diarize" | "finalize");
    if needs_meeting && meeting.is_none() {
        bail!("Не выбрана встреча для обработки.");
    }
    if meeting.is_some_and(|path| !path.is_absolute()) {
        bail!("Папка встречи должна иметь абсолютный путь.");
    }
    let mut arguments = vec![
        backend.join("engine.py").into_os_string(),
        OsString::from(command),
        OsString::from("--root"),
        root.as_os_str().to_owned(),
    ];
    if needs_meeting {
        arguments.push(OsString::from("--meeting"));
        arguments.push(meeting.unwrap().as_os_str().to_owned());
    }
    if matches!(command, "transcribe" | "diarize") {
        arguments.push(OsString::from("--speakers"));
        arguments.push(OsString::from(speakers.to_string()));
        if !diarization {
            arguments.push(OsString::from("--no-diarization"));
        }
    }
    Ok(WorkerRequest {
        arguments,
        accepts_speech_key: command == "transcribe" && settings.cloud(),
        settings,
    })
}

pub use crate::platform::apple_bundle::application_contents;

struct WorkerRequest {
    arguments: Vec<OsString>,
    accepts_speech_key: bool,
    settings: crate::application::speech_launch::SpeechSettings,
}
impl WorkerRequest {
    fn with_launch(self, mut launch: SpeechLaunch) -> WorkerSpec {
        launch.arguments.extend(self.arguments);
        WorkerSpec { executable: launch.executable, arguments: launch.arguments, guard: launch.guard, forwards_plain_progress: false, accepts_speech_key: self.accepts_speech_key, settings: Some(self.settings), contained: false }
    }
}

/// Text-model credentials never cross into an audio worker. The single speech
/// credential is preserved only for a cloud transcription spec; setup and local
/// ASR receive the same stripped environment as before.
fn sanitize_environment(command: &mut Command, accepts_speech_key: bool,
                        variables: impl IntoIterator<Item = (OsString, OsString)>) {
    for (name, _) in variables {
        if unsafe_startup_key(&name) || (sensitive_key(&name.to_string_lossy()) && !(accepts_speech_key && name == "POSLE_SPEECH_API_KEY")) {
            command.env_remove(name);
        }
    }
    command.env_remove("POSLE_API_KEY");
    if !accepts_speech_key { command.env_remove("POSLE_SPEECH_API_KEY"); }
    for name in ["__PYVENV_LAUNCHER__", "PYTHONEXECUTABLE", "PYTHONHOME", "PYTHONPATH"] {
        command.env_remove(name);
    }
}

/// These controls can run code before setup's first statement or before a
/// spawned native helper reaches its own library-integrity validation.
fn unsafe_startup_key(name: &std::ffi::OsStr) -> bool {
    let name = name.to_string_lossy().to_ascii_uppercase();
    name.starts_with("DYLD_") || name.starts_with("LD_") || name.starts_with("BASH_FUNC_")
        || matches!(name.as_str(), "BASH_ENV" | "ENV" | "SHELLOPTS" | "BASHOPTS" | "CDPATH" | "GLOBIGNORE" | "IFS" | "PS4")
}

extern "C" fn cancel_signal(signal: libc::c_int) {
    // Atomic operations are lock-free on the supported Apple Silicon target.
    CANCEL_SIGNAL.store(signal, Ordering::Relaxed);
}

struct SignalGuard {
    previous: Vec<(libc::c_int, libc::sigaction)>,
}

impl SignalGuard {
    fn install() -> Result<Self> {
        let mut guard = Self { previous: Vec::new() };
        CANCEL_SIGNAL.store(0, Ordering::Relaxed);
        for signal in [libc::SIGTERM, libc::SIGINT] {
            // sigaction/sigemptyset initialize the platform-defined C structs.
            let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
            let mut previous: libc::sigaction = unsafe { std::mem::zeroed() };
            action.sa_sigaction = cancel_signal as *const () as libc::sighandler_t;
            action.sa_flags = 0;
            unsafe { libc::sigemptyset(&mut action.sa_mask) };
            if unsafe { libc::sigaction(signal, &action, &mut previous) } != 0 {
                bail!("Не удалось подготовить безопасную отмену обработки.");
            }
            guard.previous.push((signal, previous));
        }
        Ok(guard)
    }
}

impl Drop for SignalGuard {
    fn drop(&mut self) {
        for (signal, action) in self.previous.iter().rev() {
            unsafe { libc::sigaction(*signal, action, std::ptr::null_mut()) };
        }
    }
}

fn sensitive_key(name: &str) -> bool {
    let name = name.to_ascii_uppercase();
    ["API_KEY", "ACCESS_KEY", "TOKEN", "SECRET", "PASSWORD", "CREDENTIAL", "COOKIE"]
        .iter()
        .any(|part| name.contains(part))
}

#[derive(Clone, Default)]
struct Redactor {
    values: Vec<String>,
}

impl Redactor {
    fn from_environment() -> Self { Self::from_variables(std::env::vars_os()) }

    fn from_variables(variables: impl IntoIterator<Item = (OsString, OsString)>) -> Self {
        let mut values = Vec::new();
        for (name, value) in variables {
            let name = name.to_string_lossy();
            // pip/proxy URLs may contain basic-auth credentials. They remain
            // usable for installation, but never become progress messages.
            let url_setting = ["PIP_INDEX_URL", "PIP_EXTRA_INDEX_URL", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"]
                .iter().any(|key| name.eq_ignore_ascii_case(key));
            if sensitive_key(&name) || url_setting {
                if let Some(value) = value.to_str().filter(|value| value.len() >= 4 || (name == "POSLE_SPEECH_API_KEY" && !value.is_empty())) {
                    values.push(value.to_owned());
                }
            }
        }
        values.sort_by_key(|value| std::cmp::Reverse(value.len()));
        values.dedup();
        Self { values }
    }

    fn clean(&self, text: &str, maximum: usize) -> String {
        let mut cleaned = text.to_owned();
        for secret in &self.values {
            cleaned = cleaned.replace(secret, "[hidden]");
        }
        cleaned.chars().take(maximum).collect()
    }
}

fn run(root: &Path, spec: WorkerSpec) -> Result<()> {
    run_with_completion(root, spec, OutputMode::Forward).map(drop)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum OutputMode {
    Forward,
    SpeechCheck,
    VoiceComparison,
}

fn run_with_completion(root: &Path, spec: WorkerSpec, mode: OutputMode) -> Result<Option<String>> {
    let runtime_guard = spec.guard;
    let _single_worker = WORKER_LOCK.lock().map_err(|_| anyhow!("Предыдущая обработка прервалась. Повторите попытку."))?;
    let _signals = SignalGuard::install()?;
    let initial_parent = unsafe { libc::getppid() };
    let mut command = Command::new(&spec.executable);
    let redactor = if mode == OutputMode::VoiceComparison {
        // No app settings, proxy credentials, provider keys or model overrides.
        command.env_clear()
            .env("HOME", root)
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .env("HF_HUB_OFFLINE", "1")
            .env("HF_HUB_DISABLE_IMPLICIT_TOKEN", "1")
            .env("TRANSFORMERS_OFFLINE", "1");
        // The debug host still verifies the disposable root and interpreter.
        // Release executables never forward this test setting.
        #[cfg(all(debug_assertions, target_os = "macos"))]
        if root.starts_with("/private/tmp") &&
            std::env::var("POSLE_UNVERIFIED_PYTHON_RUNTIME_FOR_TESTS").as_deref() == Ok("1") {
            command.env("POSLE_UNVERIFIED_PYTHON_RUNTIME_FOR_TESTS", "1");
        }
        Redactor::default()
    } else {
        sanitize_environment(&mut command, spec.accepts_speech_key, std::env::vars_os());
        Redactor::from_environment()
    };
    command.args(&spec.arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        // Never print stderr, command arguments, or process environments.
        .stderr(Stdio::null())
        .env("HF_HOME", root.join("cache/huggingface"))
        .env("HF_HUB_DISABLE_TELEMETRY", "1")
        .env("PYTHONUNBUFFERED", "1")
        .env("PYTHONDONTWRITEBYTECODE", "1");
    if let Some(settings) = &spec.settings {
        command.env("POSLE_JOB_SETTINGS", settings.encoded());
    }
    if let Some(guard) = &runtime_guard { guard.recheck()?; }
    if CANCEL_SIGNAL.load(Ordering::Relaxed) != 0 { bail!("Обработка остановлена."); }
    let spawned = if spec.contained { ProcessTree::spawn_contained(&mut command) } else { ProcessTree::spawn(&mut command) };
    let mut child = spawned.map_err(|_| anyhow!("Не удалось запустить модуль распознавания. Проверьте установку моделей."))?;
    let stdout = child.take_stdout().ok_or_else(|| anyhow!("Не удалось прочитать прогресс обработки."))?;
    let pipe_failed = Arc::new(AtomicBool::new(false));
    let reported_error = Arc::new(AtomicBool::new(false));
    let failed_for_reader = Arc::clone(&pipe_failed);
    let error_for_reader = Arc::clone(&reported_error);
    let plain_progress = spec.forwards_plain_progress;
    let (sender, receiver) = mpsc::channel();
    let reader = thread::Builder::new().name("posle-worker-progress".into()).spawn(move || {
        let result = match mode {
            OutputMode::VoiceComparison => read_voice_result(stdout),
            OutputMode::Forward | OutputMode::SpeechCheck => {
                forward_stdout(stdout, plain_progress, &redactor, &error_for_reader, mode == OutputMode::SpeechCheck)
                    .map(|()| None)
            }
        };
        if result.is_err() { failed_for_reader.store(true, Ordering::Release); }
        let _ = sender.send(result);
    }).map_err(|_| anyhow!("Не удалось прочитать прогресс обработки."))?;

    let mut termination_started: Option<Instant> = None;
    let mut killed = false;
    let mut cancelled = false;
    let status: ExitStatus = loop {
        // Also stop if the UI crashes before it can send SIGTERM or consume
        // another progress event. Reparenting is observable without polling UI.
        let parent_gone = initial_parent > 1 && unsafe { libc::getppid() } != initial_parent;
        if CANCEL_SIGNAL.load(Ordering::Relaxed) != 0 || pipe_failed.load(Ordering::Acquire) || parent_gone {
            cancelled |= CANCEL_SIGNAL.load(Ordering::Relaxed) != 0 || (mode == OutputMode::VoiceComparison && parent_gone);
            if termination_started.is_none() {
                let _ = child.request_stop();
                termination_started = Some(Instant::now());
            }
        }
        if !killed && termination_started.is_some_and(|start| start.elapsed() >= TERMINATE_GRACE) {
            let _ = child.kill();
            killed = true;
        }
        if let Some(status) = child.try_wait().map_err(|_| anyhow!("Не удалось дождаться завершения обработки."))? {
            break status;
        }
        thread::sleep(Duration::from_millis(25));
    };
    // A failed shell/Python may have left descendants keeping stdout open.
    let _ = child.request_stop();
    let output = match receiver.recv_timeout(TERMINATE_GRACE) {
        Ok(result) => result,
        Err(mpsc::RecvTimeoutError::Timeout) => {
            let _ = child.kill();
            receiver.recv_timeout(TERMINATE_GRACE)
                .map_err(|_| anyhow!("Не удалось завершить модуль распознавания."))?
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => bail!("Не удалось прочитать прогресс обработки."),
    };
    let _ = reader.join();
    if cancelled || CANCEL_SIGNAL.load(Ordering::Relaxed) != 0 {
        bail!("Обработка остановлена. Исходная запись сохранена.");
    }
    let result = output.map_err(|error| if mode == OutputMode::VoiceComparison {
        anyhow!(error)
    } else {
        anyhow!("Соединение с приложением прервалось. Обработка остановлена.")
    })?;
    if !status.success() {
        if reported_error.load(Ordering::Acquire) {
            return Err(ReportedWorkerError.into());
        }
        if let Some(code) = status.code() {
            bail!("Обработка не завершена (код {}). Проверьте установку моделей.", code);
        }
        if let Some(signal) = status.signal() {
            bail!("Обработка прервана системой (сигнал {}). Исходная запись сохранена.", signal);
        }
        bail!("Обработка не завершена. Исходная запись сохранена.");
    }
    if reported_error.load(Ordering::Acquire) {
        return Err(ReportedWorkerError.into());
    }
    Ok(result)
}

// Unlike the progress protocol, comparison stdout is private. Parse exactly
// one bounded object and never forward a Python message, vector or other field.
fn read_voice_result(input: impl Read) -> io::Result<Option<String>> {
    #[derive(serde::Deserialize)]
    #[serde(tag = "event", deny_unknown_fields, rename_all = "lowercase")]
    enum Frame {
        Done {
            // A missing key must be rejected, whereas explicit null is a valid result.
            #[serde(rename = "voiceMatch")]
            voice_match: Value,
        },
        Error { message: String },
    }

    const LIMIT: usize = 1024;
    let invalid = || io::Error::other(VOICE_FAILURE);
    let mut bytes = Vec::new();
    input.take((LIMIT + 1) as u64).read_to_end(&mut bytes).map_err(|_| invalid())?;
    let line = bytes.strip_suffix(b"\n").unwrap_or(&bytes);
    if bytes.len() > LIMIT || line.contains(&b'\n') || !line.trim_ascii_start().starts_with(b"{") {
        return Err(invalid());
    }
    let frame: Frame = serde_json::from_slice(line).map_err(|_| invalid())?;
    match frame {
        Frame::Done { voice_match: Value::Null } => Ok(None),
        Frame::Done { voice_match: Value::String(speaker) }
            if crate::notes::valid_voice_speaker(&speaker) => Ok(Some(speaker)),
        Frame::Error { message } => {
            let safe = VOICE_MESSAGES.into_iter().find(|&known| known == message).unwrap_or(VOICE_FAILURE);
            Err(io::Error::other(safe))
        }
        _ => Err(invalid()),
    }
}

fn write_event(event: &Value) -> io::Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, event)?;
    output.write_all(b"\n")?;
    output.flush()
}

fn forward_line(line: &[u8], plain_progress: bool, redactor: &Redactor, reported_error: &AtomicBool) -> io::Result<()> {
    if let Ok(value) = serde_json::from_slice::<Value>(line) {
        match value.get("event").and_then(Value::as_str) {
            Some("progress") => {
                let message = redactor.clean(value.get("message").and_then(Value::as_str).unwrap_or("Обрабатываю встречу…"), 2000);
                let fraction = value.get("fraction").and_then(Value::as_f64).filter(|value| value.is_finite()).unwrap_or(-1.0);
                write_event(&json!({"event": "progress", "message": message, "fraction": fraction}))?;
            }
            Some("error") => {
                reported_error.store(true, Ordering::Release);
                let message = redactor.clean(value.get("message").and_then(Value::as_str).unwrap_or("Обработка не завершена."), 2000);
                write_event(&json!({"event": "error", "message": message}))?;
            }
            // The Rust entry point emits one final done after this function.
            _ => {}
        }
    } else if plain_progress {
        let message = redactor.clean(String::from_utf8_lossy(line).trim(), 240);
        if !message.is_empty() {
            write_event(&json!({"event": "progress", "message": message, "fraction": -1.0}))?;
        }
    }
    Ok(())
}

fn forward_stdout(mut input: impl Read, plain_progress: bool, redactor: &Redactor, reported_error: &AtomicBool, speech_check: bool) -> io::Result<()> {
    let mut completed = false;
    let mut process = |line: &[u8]| -> io::Result<()> {
        if speech_check {
            let value: Value = serde_json::from_slice(line).map_err(io::Error::other)?;
            if completed { return Err(io::Error::other("Unexpected output after speech check completion")); }
            if !matches!(value["event"].as_str(), Some("done" | "progress" | "error")) {
                return Err(io::Error::other("Invalid speech check frame"));
            }
            if value["event"] == "done" {
                if value.as_object().is_none_or(|fields|fields.len()!=4)
                    || value["localInferenceVerified"] != true || value["mediaVerified"] != true
                    || value["diarizationVerified"] != false {
                    return Err(io::Error::other("Invalid speech check completion"));
                }
                completed = true;
            }
        }
        forward_line(line, plain_progress, redactor, reported_error)
    };
    let mut buffer = [0_u8; 4096];
    let mut line = Vec::with_capacity(4096);
    let mut oversized = false;
    loop {
        let count = match input.read(&mut buffer) {
            Ok(count) => count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        if count == 0 { break; }
        for byte in &buffer[..count] {
            if *byte == b'\n' {
                if !oversized { process(&line)?; }
                line.clear(); oversized = false;
            } else if !oversized {
                if line.len() < MAX_LINE_BYTES { line.push(*byte); }
                else {
                    if speech_check { return Err(io::Error::other("Oversized speech check output")); }
                    line.clear(); oversized = true;
                }
            }
        }
    }
    if !line.is_empty() && !oversized {
        process(&line)?;
    }
    if speech_check && !completed && !reported_error.load(Ordering::Acquire) {
        return Err(io::Error::other("Missing speech check completion"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use crate::platform::apple_bundle::native_host_path;
    fn worker_spec(root: &Path, backend: &Path, command: &str, meeting: Option<&Path>, speakers: u32, diarization: bool) -> Result<WorkerSpec> {
        Ok(worker_request(root,backend,command,meeting,speakers,diarization,crate::infrastructure::speech_settings::capture(root)?)?.with_launch(crate::platform::macos_speech::worker(root,&std::env::current_exe()?)?))
    }
    fn setup_spec(root: &Path, backend: &Path) -> Result<WorkerSpec> {
        validate_paths(root, backend)?;
        let launch = crate::platform::macos_speech::setup(root,backend,&std::env::current_exe()?)?;
        Ok(WorkerSpec { executable: launch.executable, arguments: launch.arguments, guard: launch.guard, forwards_plain_progress:true, accepts_speech_key:false, settings:None, contained:false })
    }

    use super::*;
    #[cfg(target_os = "macos")]
    use std::process::Child;

    fn strings(spec: &WorkerSpec) -> Vec<String> {
        spec.arguments.iter().map(|argument| argument.to_string_lossy().into_owned()).collect()
    }

    #[test]
    fn voice_comparison_requires_exactly_one_private_completion() {
        let valid = r#"{"event":"done","voiceMatch":"speaker_3"}"#;
        assert_eq!(read_voice_result(valid.as_bytes()).unwrap().as_deref(), Some("speaker_3"));
        assert_eq!(read_voice_result(b"{\"event\":\"done\",\"voiceMatch\":null}\n".as_slice()).unwrap(), None);
        for invalid in [
            "", "{}", r#"{"event":"done"}"#, r#"["done","speaker_3"]"#,
            r#"{"event":"done","voiceMatch":"self"}"#,
            r#"{"event":"done","voiceMatch":"unknown"}"#,
            r#"{"event":"done","voiceMatch":"speaker_1234567"}"#,
            r#"{"event":"done","voiceMatch":"some name"}"#,
            r#"{"event":"done","voiceMatch":[0.03,0.12]}"#,
            r#"{"event":"done","voiceMatch":null,"embedding":[0.03]}"#,
            r#"{"event":"done","voiceMatch":null,"voiceComparison":{}}"#,
            r#"{"event":"done","voiceMatch":null,"voiceMatch":"speaker_3"}"#,
            r#"{"event":"error","event":"done","voiceMatch":null}"#,
            r#"{"event":"progress","voiceMatch":null}"#,
            r#"{"event":"error","voiceMatch":null}"#,
            &format!("{valid}\n{valid}"),
            &format!("{valid}\n{{\"event\":\"error\",\"message\":\"late\"}}\n"),
            &format!("{{\"event\":\"progress\"}}\n{valid}\n"),
            &format!("{valid}{}", " ".repeat(1024)),
        ] {
            assert!(read_voice_result(invalid.as_bytes()).is_err(), "{invalid}");
        }
        assert!(read_voice_result([0xff_u8].as_slice()).is_err());
        for known in VOICE_MESSAGES {
            let failure = json!({"event":"error","message":known}).to_string();
            assert_eq!(read_voice_result(failure.as_bytes()).unwrap_err().to_string(), known);
            for injected in [
                json!({"event":"error","message":format!("{known} private")}).to_string(),
                json!({"event":"error","message":known,"details":"private"}).to_string(),
                format!("{failure}\n{valid}"),
            ] {
                assert_eq!(read_voice_result(injected.as_bytes()).unwrap_err().to_string(), VOICE_FAILURE);
            }
        }
    }

    #[test]
    fn voice_worker_gets_only_the_projection_and_must_exit_successfully() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let target = root.join("meetings/target");
        let plan = json!({
            "name":"Synthetic name", "seriesID":"private-series", "seriesRevision":4,
            "folderID":"private-folder", "targetID":"target", "referenceID":"source",
            "referenceSpeaker":"speaker_1", "referenceSHA256":"a".repeat(64), "targetSHA256":"b".repeat(64)
        });
        std::fs::write(root.join("settings.json"), br#"{"speechMode":"cloud","speechApiKey":"fixture"}"#).unwrap();
        let spec = || {
            let request = comparison_request(root, root, &target, &plan).unwrap();
            assert!(!request.accepts_speech_key);
            // Replace the interpreter only. The real supervisor still sets
            // arguments, environment, stdout limits and exit status handling.
            request.with_launch(SpeechLaunch {
                executable: "/bin/sh".into(), arguments: vec![], guard: None,
            })
        };
        let fixture = root.join("engine.py");
        std::fs::write(&fixture, r#"
            set -eu
            test "$#" -eq 5 && test "$1" = voice-compare && test "$2" = --root || exit 7
            test "$4" = --meeting && test "$5" = "$3/meetings/target" || exit 7
            test "$HF_HUB_OFFLINE" = 1 && test "$TRANSFORMERS_OFFLINE" = 1 || exit 7
            test -z "${POSLE_API_KEY-}${POSLE_SPEECH_API_KEY-}"
            printf '%s' "$POSLE_JOB_SETTINGS" > "$3/snapshot.json"
            printf '%s\n' '{"event":"done","voiceMatch":"speaker_2"}'
        "#).unwrap();
        assert_eq!(run_with_completion(root, spec(), OutputMode::VoiceComparison).unwrap().as_deref(), Some("speaker_2"));
        let actual: Value = serde_json::from_slice(&std::fs::read(root.join("snapshot.json")).unwrap()).unwrap();
        assert_eq!(actual, json!({"voiceComparison":{
            "referenceID":"source","referenceSpeaker":"speaker_1",
            "referenceSHA256":"a".repeat(64),"targetSHA256":"b".repeat(64)
        }}));
        std::fs::write(&fixture, r#"echo '{"event":"done","voiceMatch":null}'; exit 3"#).unwrap();
        assert!(run_with_completion(root, spec(), OutputMode::VoiceComparison).is_err());
        std::fs::write(&fixture, r#"echo '{"event":"error","message":"private fixture"}'"#).unwrap();
        let error = run_with_completion(root, spec(), OutputMode::VoiceComparison).unwrap_err();
        assert_eq!(error.to_string(), VOICE_FAILURE);
    }

    #[test]
    fn voice_result_checks_the_live_series_and_never_renames_a_speaker() {
        use crate::storage::atomic_json;
        use sha2::{Digest, Sha256};
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let series = "57eec006-8dcb-4177-847f-414acc89386c";
        let send = |mut command: Value| {
            command["root"] = json!(root);
            crate::request(&command).unwrap()
        };
        send(json!({"command":"series-save","series":{
            "id":series,"revision":0,"name":"Lessons","speakerCount":2,"project":"","person":""
        }}));
        for (id, label) in [("source", "Tutor"), ("target", "Other")] {
            let directory = root.join("meetings").join(id);
            atomic_json(&directory.join("meta.json"), &json!({
                "id":id,"title":"Lesson","createdAt":1,"status":"ready","source":"source.mp3",
                "speakerNames":{"speaker_1":label}
            })).unwrap();
            atomic_json(&directory.join("transcript.json"), &json!({"segments":[
                {"id":1,"start":0,"end":3,"speaker":"speaker_1","text":"Hi"},
                {"id":2,"start":3,"end":6,"speaker":"speaker_2","text":"Next"},
                {"id":3,"start":6,"end":9,"speaker":"speaker_3","text":"Overlap","overlap":true}
            ]})).unwrap();
            send(json!({"command":"speaker-plan-save","meetingID":id,"revision":0,"seriesID":series,"seriesRevision":1}));
        }
        let source = std::fs::read(root.join("meetings/source/transcript.json")).unwrap();
        send(json!({"command":"voice-reference-save","meetingID":"source","seriesID":series,"seriesRevision":1,"contextRevision":1,
                    "speaker":"speaker_1","name":"Tutor","transcriptSHA256":format!("{:x}",Sha256::digest(&source))}));
        let target = root.join("meetings/target");
        let before = std::fs::read(target.join("meta.json")).unwrap();
        let plan = crate::notes::voice_comparison(root, "target").unwrap();
        let check = |speaker| comparison_result(root, "target", &plan, speaker);
        assert_eq!(check(Some("speaker_2")).unwrap(), json!({"voiceMatch":"speaker_2","voiceComparison":plan}));
        for speaker in [None, Some("speaker_1")] {
            assert_eq!(check(speaker).unwrap(), json!({"voiceMatch":null,"voiceComparison":plan}));
        }
        for invalid in ["self", "unknown", "speaker_3", "speaker_99"] {
            assert!(check(Some(invalid)).is_err());
        }
        let mut stale = plan.clone();
        stale["seriesRevision"] = json!(1);
        assert!(comparison_result(root, "target", &stale, Some("speaker_2")).is_err());
        assert_eq!(std::fs::read(target.join("meta.json")).unwrap(), before);
        // Even equivalent transcript JSON with different bytes invalidates an in-flight result.
        let mut changed = std::fs::read(target.join("transcript.json")).unwrap();
        changed.push(b' ');
        std::fs::write(target.join("transcript.json"), changed).unwrap();
        assert!(check(Some("speaker_2")).is_err());
        assert!(check(None).is_err());
    }

    #[test]
    fn speech_check_requires_one_closed_completion_not_just_successful_eof() {
        let valid = json!({"event":"done","localInferenceVerified":true,"mediaVerified":true,"diarizationVerified":false}).to_string();
        let redactor = Redactor::from_variables(Vec::<(OsString,OsString)>::new());
        for bytes in [String::new(), "{}\n".into(), "{\"event\":\"done\"}\n".into(),
            format!("{valid}\n{valid}\n"), format!("{valid}\n{{\"event\":\"error\",\"message\":\"late\"}}\n"),
            format!("{}\n",json!({"event":"done","localInferenceVerified":false,"mediaVerified":true,"diarizationVerified":false})),
            "x".repeat(MAX_LINE_BYTES+1)] {
            assert!(forward_stdout(bytes.as_bytes(),false,&redactor,&AtomicBool::new(false),true).is_err());
        }
        assert!(forward_stdout(format!("{valid}\n").as_bytes(),false,&redactor,&AtomicBool::new(false),true).is_ok());
    }

    #[test]
    fn preflight_has_no_meeting_or_credential_grant() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("settings.json"), br#"{"speechMode":"local","diarization":false,"asrModelPath":"/selected/model","speechApiKey":"private-probe-fixture"}"#).unwrap();
        let spec = worker_spec(root.path(), Path::new("/trusted/backend"), "check-local", None, 0, false).unwrap();
        assert!(!spec.settings.as_ref().unwrap().encoded().contains("private-probe-fixture"));
        assert!(!spec.accepts_speech_key);
        let arguments = strings(&spec);
        assert!(arguments.iter().any(|value| value == "check-local"));
        assert!(!arguments.iter().any(|value| matches!(value.as_str(), "--meeting" | "--speakers")));
    }

    #[test]
    fn worker_receives_the_same_snapshot_after_live_selection_changes() {
        let root = tempfile::tempdir().unwrap();
        let settings = root.path().join("settings.json");
        std::fs::write(&settings, br#"{"speechMode":"local","asrModelPath":"/original/model"}"#).unwrap();
        let mut spec = worker_spec(root.path(), Path::new("/tmp/backend"), "transcribe", Some(Path::new("/tmp/meeting")), 0, false).unwrap();
        assert!(!spec.accepts_speech_key);
        std::fs::write(&settings, br#"{"speechMode":"cloud","asrModelPath":"/changed/model"}"#).unwrap();
        let received = root.path().join("received.json");
        // This fixture replaces the platform process adapter, not settings selection.
        spec.guard = None;
        spec.executable = "/bin/sh".into();
        spec.arguments = vec!["-c".into(), "printf '%s' \"$POSLE_JOB_SETTINGS\" > \"$1\"".into(), "fixture".into(), received.clone().into_os_string()];
        run(root.path(), spec).unwrap();
        let value: Value = serde_json::from_slice(&std::fs::read(received).unwrap()).unwrap();
        assert_eq!(value["speechMode"], "local");
        assert_eq!(value["asrModelPath"], "/original/model");
    }

    #[test]
    fn invalid_runtime_guard_prevents_spawning_any_child() {
        struct Refuse;
        impl RuntimeGuard for Refuse {
            fn recheck(&self) -> Result<()> { bail!("selected runtime changed") }
        }
        let root = tempfile::tempdir().unwrap();
        let marker = root.path().join("must-not-exist");
        let spec = WorkerSpec { executable: "/usr/bin/touch".into(), arguments: vec![marker.clone().into_os_string()], guard: Some(Box::new(Refuse)), forwards_plain_progress:false, accepts_speech_key:false, settings:None, contained:false };
        assert!(run(root.path(),spec).unwrap_err().to_string().contains("selected runtime changed"));
        assert!(!marker.exists());
    }

    #[test]
    fn transcription_arguments_keep_unicode_spaces_and_shell_text_literal() {
        let root = Path::new("/tmp/После данные");
        let backend = Path::new("/Applications/После.app/Contents/Resources/backend");
        let meeting = Path::new("/tmp/После данные/meetings/$(touch impossible); моя встреча");
        let spec = worker_spec(root, backend, "transcribe", Some(meeting), 3, false).unwrap();
        assert_eq!(spec.executable, std::env::current_exe().unwrap());
        assert_eq!(strings(&spec), vec![
            "--posle-python-host", "/tmp/После данные/runtime/venv/bin/python",
            "/Applications/После.app/Contents/Resources/backend/engine.py", "transcribe", "--root",
            "/tmp/После данные", "--meeting", "/tmp/После данные/meetings/$(touch impossible); моя встреча",
            "--speakers", "3", "--no-diarization",
        ]);
    }

    #[test]
    fn production_selects_branded_helper_and_development_keeps_native_engine() {
        let fixture = tempfile::tempdir().unwrap();
        let contents = fixture.path().join("After.app/Contents");
        let bundled = contents.join("MacOS/posle-engine");
        let directory = contents.join("Helpers/После Распознавание.app/Contents/MacOS");
        let current = directory.join("After Speech");
        let legacy = directory.join("После Речь");
        std::fs::create_dir_all(&directory).unwrap();
        assert_eq!(native_host_path(&bundled), current);
        std::fs::write(&legacy, b"legacy").unwrap();
        assert_eq!(native_host_path(&bundled), legacy);
        std::fs::write(&current, b"current").unwrap();
        assert_eq!(native_host_path(&bundled), current);
        let processing = contents.join("Helpers/После Обработка.app/Contents/MacOS/After Processing");
        assert_eq!(native_host_path(&processing), current);
        assert_eq!(application_contents(&processing), Some(contents.as_path()));
        let development = Path::new("/tmp/build/debug/posle-engine");
        assert_eq!(native_host_path(development), development);
        assert!(application_contents(development).is_none());
    }

    #[test]
    fn rejects_ai_commands_and_missing_or_relative_paths() {
        let root = Path::new("/tmp/data");
        let backend = Path::new("/tmp/backend");
        for command in ["summarize", "example", "review", "pull", "check", "transcribe; echo secret"] {
            assert!(worker_spec(root, backend, command, None, 0, true).is_err());
        }
        assert!(worker_spec(root, backend, "transcribe", None, 0, true).is_err());
        assert!(worker_spec(root, backend, "finalize", Some(Path::new("relative")), 0, true).is_err());
        assert!(worker_spec(Path::new("relative"), backend, "prepare", None, 0, true).is_err());
        assert!(setup_spec(root, Path::new("relative")).is_err());
    }

    #[test]
    fn non_transcription_commands_do_not_receive_speaker_options() {
        for command in ["prepare", "install-local", "finalize"] {
            let spec = worker_spec(Path::new("/tmp/data"), Path::new("/tmp/backend"), command, Some(Path::new("/tmp/meeting")), 4, false).unwrap();
            assert!(!strings(&spec).iter().any(|argument| argument == "--speakers" || argument == "--no-diarization"));
        }
    }

    #[test]
    fn setup_uses_bash_file_arguments_and_no_command_string() {
        let spec = setup_spec(Path::new("/tmp/a b; literal"), Path::new("/tmp/моё приложение")).unwrap();
        assert_eq!(spec.executable, Path::new("/bin/bash"));
        let expected_host = native_host_path(&std::env::current_exe().unwrap());
        assert_eq!(strings(&spec), vec!["-p", "/tmp/моё приложение/setup.sh", "/tmp/a b; literal", expected_host.to_str().unwrap()]);
        assert!(spec.forwards_plain_progress);
    }

    #[test]
    fn redacts_secrets_before_truncating_and_removes_provider_variables() {
        let redactor = Redactor { values: vec!["private-provider-key".into()] };
        assert_eq!(redactor.clean("private-provider-key failed", 100), "[hidden] failed");
        for key in ["POSLE_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "HF_TOKEN", "AWS_SECRET_ACCESS_KEY"] {
            assert!(sensitive_key(key));
        }
        assert!(!sensitive_key("PATH"));
        assert!(!sensitive_key("HOME"));
    }

    #[test]
    fn only_cloud_transcription_specs_may_receive_the_speech_key() {
        let root = tempfile::tempdir().unwrap();
        let backend = Path::new("/tmp/backend");
        let meeting = Path::new("/tmp/meeting");
        std::fs::write(root.path().join("settings.json"), r#"{"speechMode":"cloud"}"#).unwrap();
        for command in ["prepare", "transcribe", "diarize", "finalize", "install-local"] {
            let spec = worker_spec(root.path(), backend, command, Some(meeting), 0, true).unwrap();
            assert_eq!(spec.accepts_speech_key, command == "transcribe");
        }
        assert!(!setup_spec(root.path(), backend).unwrap().accepts_speech_key);
        for content in [r#"{"speechMode":"local"}"#, r#"{"mode":"cloud"}"#] {
            std::fs::write(root.path().join("settings.json"), content).unwrap();
            assert!(!worker_spec(root.path(), backend, "transcribe", Some(meeting), 0, true).unwrap().accepts_speech_key);
        }
        std::fs::remove_file(root.path().join("settings.json")).unwrap();
        assert!(!crate::infrastructure::speech_settings::capture(root.path()).unwrap().cloud());
        let target = root.path().join("linked-settings.json");
        std::fs::write(&target, r#"{"speechMode":"cloud"}"#).unwrap();
        std::os::unix::fs::symlink(&target, root.path().join("settings.json")).unwrap();
        assert!(crate::infrastructure::speech_settings::capture(root.path()).is_err());
    }

    #[test]
    fn queued_speech_credentials_follow_the_validated_snapshot_in_isolated_children() {
        use std::os::unix::ffi::OsStringExt;
        const CHILD_ROOT: &str = "POSLE_TEST_WORKER_SNAPSHOT_ROOT";
        const EXPECT_KEY: &str = "POSLE_TEST_WORKER_EXPECT_SPEECH_KEY";
        const OVERSIZED: &str = "POSLE_TEST_WORKER_OVERSIZED_SNAPSHOT";
        if let Some(root) = std::env::var_os(CHILD_ROOT) {
            let root = Path::new(&root);
            let expected = std::env::var(EXPECT_KEY).unwrap() == "true";
            // Linux limits each exec environment string. Construct the rejected
            // snapshot after entering this isolated test process, preserving
            // the real environment-based authorization check without E2BIG.
            if std::env::var_os(OVERSIZED).is_some() {
                std::env::set_var("POSLE_JOB_SETTINGS", format!(r#"{{"speechMode":"cloud","focus":"{}"}}"#, "x".repeat(256 * 1024)));
            }
            for name in ["prepare", "transcribe", "diarize", "finalize", "install-local"] {
                let result = worker_spec(root, Path::new("/tmp/backend"), name, Some(Path::new("/tmp/meeting")), 0, true);
                let spec = match result {
                    Ok(spec) => spec,
                    Err(_) => { assert!(!expected); continue; }
                };
                let authorized = name == "transcribe" && expected;
                assert_eq!(spec.accepts_speech_key, authorized, "{name}");
                let variables: Vec<(OsString, OsString)> = [
                    ("POSLE_SPEECH_API_KEY", "synthetic-speech-key"),
                    ("POSLE_API_KEY", "synthetic-text-key"),
                    ("OPENAI_API_KEY", "synthetic-other-key"),
                ].into_iter().map(|(key,value)| (key.into(),value.into())).collect();
                let mut child = Command::new("/usr/bin/env");
                child.env_clear().envs(variables.clone());
                sanitize_environment(&mut child, spec.accepts_speech_key, variables);
                let output = child.output().unwrap();
                assert!(output.status.success());
                let text = String::from_utf8(output.stdout).unwrap();
                assert_eq!(text.contains("POSLE_SPEECH_API_KEY=synthetic-speech-key"), authorized);
                assert!(!text.contains("POSLE_API_KEY="));
                assert!(!text.contains("OPENAI_API_KEY="));
                assert!(!strings(&spec).iter().any(|arg| arg.contains("synthetic-speech-key") || arg.contains("speechMode")));
            }
            assert!(!setup_spec(root, Path::new("/tmp/backend")).unwrap().accepts_speech_key);
            return;
        }
        let root = tempfile::tempdir().unwrap();
        let mut cases = vec![
            (Some(OsString::from(r#"{"speechMode":"cloud"}"#)), "local", true),
            (Some(OsString::from(r#"{"speechMode":"local"}"#)), "cloud", false),
            (None, "cloud", true),
            (None, "local", false),
        ];
        for raw in ["", "broken", "null", "[]", r#"["cloud"]"#, "{}", r#"{"mode":"cloud"}"#,
                    r#"{"speechMode":true}"#, r#"{"speechMode":null}"#] {
            cases.push((Some(raw.into()), "cloud", false));
        }
        cases.push((Some(format!(r#"{{"speechMode":"cloud","focus":"{}"}}"#, "x".repeat(256 * 1024)).into()), "cloud", false));
        cases.push((Some(OsString::from_vec(vec![0xff])), "cloud", false));
        for (index, (snapshot, disk_mode, expected)) in cases.into_iter().enumerate() {
            std::fs::write(root.path().join("settings.json"), json!({"speechMode":disk_mode}).to_string()).unwrap();
            let mut child = Command::new(std::env::current_exe().unwrap());
            child.args(["--exact", "worker::tests::queued_speech_credentials_follow_the_validated_snapshot_in_isolated_children", "--nocapture"])
                .env(CHILD_ROOT, root.path()).env(EXPECT_KEY, expected.to_string()).env_remove("POSLE_JOB_SETTINGS").env_remove(OVERSIZED);
            if let Some(snapshot) = snapshot {
                if snapshot.to_str().is_some_and(|raw| raw.len() > 256 * 1024) {
                    child.env(OVERSIZED, "1");
                } else {
                    child.env("POSLE_JOB_SETTINGS", snapshot);
                }
            }
            let output = child.output().unwrap();
            assert!(output.status.success(), "isolated case {index}: {}\n{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
        }
    }

    #[test]
    fn actual_child_receives_only_authorized_speech_credential() {
        let variables: Vec<(OsString, OsString)> = [
            ("POSLE_SPEECH_API_KEY", "test-only-speech-key"),
            ("POSLE_API_KEY", "test-text-key"), ("OPENAI_API_KEY", "other-text-key"),
            ("HF_TOKEN", "test-hf-token"), ("AWS_SECRET_ACCESS_KEY", "test-aws-secret"),
            ("PYTHONPATH", "/untrusted/python"), ("SAFE_SETTING", "retained"),
            ("BASH_ENV", "/untrusted/startup"), ("ENV", "/untrusted/startup"), ("SHELLOPTS", "xtrace"),
            ("BASHOPTS", "expand_aliases"), ("BASH_FUNC_echo%%", "() { false; }"),
            ("DYLD_INSERT_LIBRARIES", "/untrusted/library"), ("LD_PRELOAD", "/untrusted/library"),
        ].into_iter().map(|(key, value)| (key.into(), value.into())).collect();
        for accepts_speech_key in [false, true] {
            let mut child = Command::new("/usr/bin/env");
            child.env_clear().envs(variables.clone());
            sanitize_environment(&mut child, accepts_speech_key, variables.clone());
            let output = child.output().unwrap();
            assert!(output.status.success());
            let text = String::from_utf8(output.stdout).unwrap();
            assert_eq!(text.contains("POSLE_SPEECH_API_KEY=test-only-speech-key"), accepts_speech_key);
            assert!(text.contains("SAFE_SETTING=retained"));
            for forbidden in ["POSLE_API_KEY=", "OPENAI_API_KEY=", "HF_TOKEN=", "AWS_SECRET_ACCESS_KEY=", "PYTHONPATH=", "BASH_ENV=", "ENV=", "SHELLOPTS=", "BASHOPTS=", "BASH_FUNC_", "DYLD_", "LD_PRELOAD="] {
                assert!(!text.contains(forbidden));
            }
            let redactor = Redactor::from_variables(variables.clone());
            assert_eq!(redactor.clean("speech test-only-speech-key; text test-text-key", 200), "speech [hidden]; text [hidden]");
            assert!(!redactor.clean(&text, 2000).contains("test-only-speech-key"));
        }
        let short = Redactor::from_variables([(OsString::from("POSLE_SPEECH_API_KEY"), OsString::from("abc"))]);
        assert_eq!(short.clean("key: abc", 100), "key: [hidden]");
    }

    #[test]
    fn installer_never_executes_shell_environment_before_its_verifier_guard() {
        let temp = tempfile::tempdir().unwrap();
        let backend = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().join("backend");
        let startup = temp.path().join("startup.sh");
        let marker = temp.path().join("startup-executed");
        std::fs::write(&startup, ": > \"$POSLE_TEST_STARTUP_MARKER\"\nexit 73\n").unwrap();
        for privileged in [true, false] {
            let mut spec = setup_spec(temp.path(), &backend).unwrap();
            *spec.arguments.last_mut().unwrap() = OsString::from("/nonexistent-posle-test-host");
            if !privileged { assert_eq!(spec.arguments.remove(0), "-p"); }
            let variables: Vec<(OsString, OsString)> = vec![
                ("PATH".into(), "/usr/bin:/bin".into()), ("BASH_ENV".into(), startup.as_os_str().to_owned()),
                ("ENV".into(), startup.as_os_str().to_owned()), ("POSLE_TEST_STARTUP_MARKER".into(), marker.as_os_str().to_owned()),
                ("BASH_FUNC_echo%%".into(), r#"() { /usr/bin/touch "$POSLE_TEST_STARTUP_MARKER"; }"#.into()),
            ];
            let mut command = Command::new(spec.executable);
            command.args(spec.arguments).env_clear().envs(variables.clone());
            // Check each protection independently: privileged bash ignores even
            // an explicitly supplied startup; sanitization also protects bash
            // without -p if a future caller accidentally drops that argument.
            if !privileged { sanitize_environment(&mut command, false, variables); }
            let output = command.output().unwrap();
            assert!(!output.status.success());
            assert_ne!(output.status.code(), Some(73));
            assert!(!marker.exists(), "Shell startup ran before the verifier guard");
            assert!(!temp.path().join("runtime").exists(), "Setup advanced past its missing-verifier guard");
        }
    }

    // This helper runs only in a separate copy of the test binary: sending
    // SIGTERM to the ordinary cargo test runner would disturb unrelated tests.
    #[test]
    fn cancellation_helper() {
        let Some(directory) = std::env::var_os("POSLE_WORKER_TEST_DIRECTORY") else { return; };
        let directory = PathBuf::from(directory);
        let result = run(&directory, WorkerSpec {
            guard: None,
            executable: PathBuf::from("/bin/bash"),
            arguments: vec![directory.join("fixture.sh").into_os_string(), directory.join("pids").into_os_string()],
            forwards_plain_progress: false,
            accepts_speech_key: false,
            settings: None,
            contained: false,
        });
        assert!(result.unwrap_err().to_string().contains("остановлена"));
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn sigterm_to_adapter_terminates_worker_and_its_descendant() {
        use std::fs;
        use std::time::{SystemTime, UNIX_EPOCH};

        struct Fixture {
            directory: PathBuf,
            helper: Option<Child>,
            pids: Vec<libc::pid_t>,
        }
        impl Drop for Fixture {
            fn drop(&mut self) {
                // Cleanup also runs if an assertion fails.
                for pid in &self.pids { unsafe { libc::kill(*pid, libc::SIGKILL); } }
                if let Some(helper) = &mut self.helper {
                    let _ = helper.kill();
                    let _ = helper.wait();
                }
                let _ = fs::remove_dir_all(&self.directory);
            }
        }
        let unique = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let directory = std::env::temp_dir().join(format!("posle-worker-cancel-{}-{unique}", std::process::id()));
        fs::create_dir(&directory).unwrap();
        let mut fixture = Fixture { directory, helper: None, pids: Vec::new() };
        fs::write(fixture.directory.join("fixture.sh"), "#!/bin/bash\nsleep 120 &\nprintf '%s\\n%s\\n' \"$$\" \"$!\" > \"$1\"\nwait\n").unwrap();
        fixture.helper = Some(Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "worker::tests::cancellation_helper", "--nocapture", "--test-threads=1"])
            .env("POSLE_WORKER_TEST_DIRECTORY", &fixture.directory)
            .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null())
            .spawn().unwrap());
        let started = Instant::now();
        while fixture.pids.len() != 2 && started.elapsed() < Duration::from_secs(5) {
            if let Ok(text) = fs::read_to_string(fixture.directory.join("pids")) {
                if text.ends_with('\n') {
                    fixture.pids = text.lines().filter_map(|line| line.parse().ok()).collect();
                }
            }
            if fixture.pids.len() == 2 { break; }
            thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(fixture.pids.len(), 2, "worker did not start");
        let helper_pid = fixture.helper.as_ref().unwrap().id() as libc::pid_t;
        assert_eq!(unsafe { libc::kill(helper_pid, libc::SIGTERM) }, 0);
        let stopped = Instant::now();
        let status = loop {
            if let Some(status) = fixture.helper.as_mut().unwrap().try_wait().unwrap() { break status; }
            assert!(stopped.elapsed() < Duration::from_secs(6), "adapter failed to stop");
            thread::sleep(Duration::from_millis(20));
        };
        assert!(status.success(), "isolated cancellation test failed");
        // launchd may need a brief moment to reap an orphaned sleep process.
        let reaping = Instant::now();
        while fixture.pids.iter().any(|pid| unsafe { libc::kill(*pid, 0) } == 0)
            && reaping.elapsed() < Duration::from_secs(2) {
            thread::sleep(Duration::from_millis(20));
        }
        for pid in &fixture.pids {
            assert_eq!(unsafe { libc::kill(*pid, 0) }, -1, "worker descendant survived cancellation");
        }
    }
}
