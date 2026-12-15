//! The executable only forwards to the library (`fn_notifier::runtime`), with the arguments after its name.

fn main() -> std::process::ExitCode {
    fn_notifier::runtime::main(std::env::args_os().skip(1))
}
