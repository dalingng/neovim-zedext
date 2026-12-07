mod commands;
mod dap;
mod mcp;

use clap::Parser;
use commands::{Cli, run};

fn main() {
    let cli = Cli::parse();
    std::process::exit(run(cli));
}
