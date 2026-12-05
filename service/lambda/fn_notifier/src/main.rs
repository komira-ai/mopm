//! The executable only forwards to the library (`fn_notifier::runtime`).

fn main() -> std::process::ExitCode {
    fn_notifier::runtime::main()
}
