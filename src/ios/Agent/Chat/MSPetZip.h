#pragma once
#include <stddef.h>
// Borrowed buffers live only for the duration of this synchronous callback.
typedef int (*MSPetSink)(void *, const char *, const void *, size_t);
int MSPetVisitZip(const void *bytes, size_t length, MSPetSink sink, void *context);
