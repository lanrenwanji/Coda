//
//  blob_swap.h
//  blobswap
//
//  Created by ruter on 12.12.26.
//

#import <Foundation/Foundation.h>

extern int64_t sandbox_extension_consume(const char *token);
extern char *sandbox_extension_issue_file(const char *extension_class, const char *path, uint32_t flags);

bool bs_grant(const char *target);
const char *bs_get_log(void);
void bs_clear_log(void);

// 二改增量：丢弃现有 XPC 连接，下次 bs_grant 重新建连（上游无此函数，算法不变）。
void bs_reset_connection(void);
