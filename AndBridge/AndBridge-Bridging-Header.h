#if __has_include(<libmtp.h>)
#include <libmtp.h>
#else
#error "Run 'bash Scripts/build-mtp-dependencies.sh' before building AndBridge."
#endif
