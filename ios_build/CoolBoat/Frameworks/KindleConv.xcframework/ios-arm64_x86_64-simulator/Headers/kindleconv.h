#ifndef KINDLECONV_H
#define KINDLECONV_H

#ifdef __cplusplus
extern "C" {
#endif

/* 返回 0 成功，非 0 失败；失败原因见 kindleconv_last_error() */
int kindleconv_convert_file(const char *input_path, const char *output_path);

/* 返回最近一次错误的 UTF-8 字符串指针，调用方应立即复制，勿长期持有 */
const char *kindleconv_last_error(void);

/* 引擎版本字符串 */
const char *kindleconv_version(void);

#ifdef __cplusplus
}
#endif

#endif
