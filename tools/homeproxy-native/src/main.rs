mod body;
mod filter;
mod logscan;
mod probe;
mod score;
mod speeds;
mod update;
mod util;

use std::env;
use std::process;

fn main() {
    let args: Vec<String> = env::args().collect();
    let code = match args.get(1).map(String::as_str) {
        Some("filter-sub") => filter::run(&args[2..]),
        Some("parse-nodes") => update::run(&args[2..]),
        Some("detect-format") => body::run_detect(&args[2..]),
        Some("parse-subscription") => body::run_parse(&args[2..]),
        Some("score-eval") => score::run(&args[2..]),
        _ => {
            eprintln!(
                "usage: homeproxy-native filter-sub <body_file> [mode] <keywords_file> | parse-nodes <nodes_file> <with_utls> <with_quic> | detect-format <body_file> | parse-subscription <body_file> | score-eval <op> <payload_file>"
            );
            64
        }
    };
    process::exit(code);
}
