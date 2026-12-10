//! Prints the enclave's first three measurements, PCR0 to PCR2, as its
//! security module reports them. They identify the image the enclave booted.

use aws_nitro_enclaves_nsm_api::api::{Request, Response};
use aws_nitro_enclaves_nsm_api::driver::{nsm_exit, nsm_init, nsm_process_request};

fn main() {
    let fd = nsm_init();
    if fd < 0 {
        eprintln!("pcrs: cannot open /dev/nsm");
        std::process::exit(1);
    }

    for index in 0..3u16 {
        match nsm_process_request(fd, Request::DescribePCR { index }) {
            Response::DescribePCR { lock, data } => {
                let hex: String = data.iter().map(|byte| format!("{byte:02x}")).collect();
                println!("PCR{index}: {hex} locked={lock}");
            }
            other => {
                eprintln!("pcrs: PCR{index}: unexpected answer {other:?}");
                std::process::exit(1);
            }
        }
    }

    nsm_exit(fd);
}
