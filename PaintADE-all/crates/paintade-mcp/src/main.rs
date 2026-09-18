fn main() {
    if std::env::args().any(|argument| argument == "--selftest") {
        std::process::exit(if paintade_mcp::run_selftest() { 0 } else { 1 });
    }
    std::process::exit(paintade_mcp::run_stdio());
}
