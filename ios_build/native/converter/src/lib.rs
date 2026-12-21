//! iOS C ABI bridge: EPUB bytes -> AZW3/KF8 bytes using the Kindling engine.
//! Same engine as the Android build (kindling-mobi), exposed as a C static library
//! so Swift can call it directly with no JNI.

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::path::Path;
use std::sync::{Mutex, OnceLock};
use std::panic::{catch_unwind, AssertUnwindSafe};

static LAST_ERROR: OnceLock<Mutex<CString>> = OnceLock::new();

fn error_slot() -> &'static Mutex<CString> {
    LAST_ERROR.get_or_init(|| Mutex::new(CString::new("").unwrap()))
}

fn set_error(msg: &str) {
    let safe = msg.replace('\0', " ");
    let c = CString::new(safe).unwrap_or_else(|_| CString::new("unknown error").unwrap());
    if let Ok(mut slot) = error_slot().lock() {
        *slot = c;
    }
}

fn convert_file(input: &str, output: &str) -> Result<(), String> {
    let inp = Path::new(input);
    let out = Path::new(output);

    let (temp_dir, opf_path) = kindling::epub::extract_epub(inp)
        .map_err(|e| format!("无法解包 EPUB：{}", e))?;

    let result = kindling::mobi::build_mobi(
        &opf_path,
        out,
        false,  // no_compress
        false,  // headwords_only
        None,   // srcs_data
        false,  // include_cmet
        false,  // no_hd_images
        false,  // creator_tag
        true,   // kf8_only -> AZW3
        None,   // doc_type
        false,  // kindle_limits
        false,  // self_check (strict validation rejects many sideloaded books)
        false,  // kindlegen_parity
        false,  // strict_accents
        false,  // fold_accents
        false,  // force_user_fonts
    );

    kindling::epub::cleanup_temp_dir(&temp_dir);

    result.map_err(|e| {
        let msg = format!("{}", e);
        if msg.chars().count() > 400 {
            let tail: String = msg.chars().rev().take(400).collect::<Vec<_>>().into_iter().rev().collect();
            format!("转换失败：{}", tail)
        } else {
            format!("转换失败：{}", msg)
        }
    })
}

/// 把 input_path 上的 EPUB 转成 output_path 上的 AZW3。
/// 返回 0 表示成功，非 0 表示失败（详细信息用 kindleconv_last_error 读取）。
#[no_mangle]
pub extern "C" fn kindleconv_convert_file(
    input_path: *const c_char,
    output_path: *const c_char,
) -> c_int {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if input_path.is_null() || output_path.is_null() {
            set_error("路径参数为空");
            return 1;
        }
        let input = unsafe { CStr::from_ptr(input_path) };
        let output = unsafe { CStr::from_ptr(output_path) };
        let inp = match input.to_str() {
            Ok(s) => s.to_string(),
            Err(_) => { set_error("输入路径不是合法 UTF-8"); return 1; }
        };
        let out = match output.to_str() {
            Ok(s) => s.to_string(),
            Err(_) => { set_error("输出路径不是合法 UTF-8"); return 1; }
        };
        match convert_file(&inp, &out) {
            Ok(()) => 0,
            Err(msg) => { set_error(&msg); 1 }
        }
    }));

    match result {
        Ok(code) => code,
        Err(_) => { set_error("转换引擎内部异常"); 2 }
    }
}

/// 返回最近一次转换失败的说明（UTF-8，调用方应立即复制）。
#[no_mangle]
pub extern "C" fn kindleconv_last_error() -> *const c_char {
    match error_slot().lock() {
        Ok(slot) => slot.as_ptr(),
        Err(_) => b"\0".as_ptr() as *const c_char,
    }
}

/// 引擎版本字符串。
#[no_mangle]
pub extern "C" fn kindleconv_version() -> *const c_char {
    b"kindling 0.46.3\0".as_ptr() as *const c_char
}
