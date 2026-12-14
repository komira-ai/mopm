//! The `tls_front` executable: everything is in `mopm_testing::tls_front`.

fn main() -> Result<(), mopm_testing::tls_front::FrontError> {
    mopm_testing::tls_front::main_with(
        std::env::args_os().skip(1),
        std::io::stdin(),
        std::io::stdout(),
    )
}
