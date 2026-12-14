//! The Lambda executable: everything is in the library, which reads the command line (`fn_web_login::args`).

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), fn_web_login::RunError> {
    fn_web_login::run(std::env::args_os().skip(1)).await
}
