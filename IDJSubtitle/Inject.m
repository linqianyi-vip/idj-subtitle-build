#import <Foundation/Foundation.h>
extern void idjsub_start(void);
__attribute__((constructor)) static void IDJSubInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ idjsub_start(); });
}
