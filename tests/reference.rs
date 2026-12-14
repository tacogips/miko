// Compile after copying Noko's core/vendor.rs into the same scratch directory.
mod vendor;
use vendor::Vendor;
fn main() {
    for v in Vendor::ALL {
        assert_eq!(v.to_string().parse::<Vendor>().unwrap(), v);
        println!("{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}", v, v.default_executable().unwrap_or(""),
            v.default_api_key_env().unwrap_or(""), v.is_cli(), v.supports_mcp(), v.supports_models(),
            v.supports_usage(), v.supports_transcription(), v.pricing_lookup_keys("example").join(","));
    }
}
