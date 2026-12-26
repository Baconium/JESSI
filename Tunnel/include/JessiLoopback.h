#ifndef JESSI_LOOPBACK_H
#define JESSI_LOOPBACK_H

// 1: running in this process (balance with Stop); 0: port held by another
// process; -1: couldn't start. Calls are thread safe and reference counted.
int JessiLoopbackStart(void);
void JessiLoopbackStop(void);
// Wait for a nonce to return through the shared profile (at most 30 seconds).
int JessiLoopbackWait(int milliseconds);

#endif
