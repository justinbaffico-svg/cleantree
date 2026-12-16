use clap::Parser;
use cleantree_daemon::Paths;
use std::path::PathBuf;

#[derive(Parser)]
#[command(
    name = "cleantreed",
    version,
    about = "Run the CleanTree background daemon"
)]
struct Args {
    /// Socket path (or CLEANTREE_SOCKET)
    #[arg(long)]
    socket: Option<PathBuf>,
    /// Daemon state directory (or CLEANTREE_DATA_DIR)
    #[arg(long)]
    data_dir: Option<PathBuf>,
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // Move CWD out of the launching directory so the daemon never pins an external drive.
    let _ = std::env::set_current_dir("/");
    let args = Args::parse();
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .init();
    cleantree_daemon::run(Paths::resolve(args.socket, args.data_dir)?).await
}
