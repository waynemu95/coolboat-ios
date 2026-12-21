#ifndef KINDLECONV_BRIDGE_H
#define KINDLECONV_BRIDGE_H

// Weak linkage: the app still builds and runs before the XCFramework is compiled.
// KindleConverter checks these pointers for nil before calling.
int kindleconv_convert_file(const char *input_path, const char *output_path) __attribute__((weak));
const char *kindleconv_last_error(void) __attribute__((weak));
const char *kindleconv_version(void) __attribute__((weak));

#endif
