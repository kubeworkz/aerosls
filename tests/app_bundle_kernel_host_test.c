/*
 * app_bundle_kernel_host_test.c — the runner for increment A1a's host gate.
 *
 * It does one thing: open the file named on the command line, hand its bytes
 * to the KERNEL reader (kernel/app_bundle.c), and print the verdict. The
 * comparison against the expected code lives in tests/app_bundle_kernel_check.sh,
 * which builds the fixtures with tools/app_bundle.py — so neither side grades
 * itself: the Python writer produces the bytes and the C reader judges them.
 *
 * Usage: app_bundle_kernel_host_test <bundle> [expected-code]
 *   Prints  "OK <digest-hex>"  when the reader accepts,
 *           "GOT <code>"       when it refuses,
 *           "TRUNCATE <bytes>" when the file does not fit a uint32_t length.
 * Exit: 0 when there is no expectation or it matches, 1 when it differs,
 *       2 for an unusable invocation.
 */
#include "kernel/app_bundle.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char** argv) {
    if (argc < 2 || argc > 3) {
        fprintf(stderr, "usage: %s <bundle> [expected-code]\n", argv[0]);
        return 2;
    }

    FILE* f = fopen(argv[1], "rb");
    if (!f) {
        fprintf(stderr, "cannot open %s\n", argv[1]);
        return 2;
    }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 2; }
    long size = ftell(f);
    if (size < 0) { fclose(f); return 2; }
    rewind(f);
    if (size > (long)0xFFFFFFFFu) {
        fclose(f);
        printf("TRUNCATE %ld\n", size);
        return 0;
    }

    uint8_t* buf = (uint8_t*)malloc((size_t)size ? (size_t)size : 1);
    if (!buf) { fclose(f); return 2; }
    if (size > 0 && fread(buf, 1, (size_t)size, f) != (size_t)size) {
        fprintf(stderr, "short read on %s\n", argv[1]);
        free(buf);
        fclose(f);
        return 2;
    }
    fclose(f);

    struct AppBundleView view;
    int rc = app_bundle_read(buf, (uint32_t)size, &view);

    char got[64];
    if (rc == AB_OK) {
        char hex[2 * AB_DIGEST_LEN + 1];
        for (int i = 0; i < AB_DIGEST_LEN; i++) {
            snprintf(hex + 2 * i, 3, "%02x", view.digest[i]);
        }
        printf("OK %s\n", hex);
        /* The cold split, so a caller can check the split itself: a plain
         * bundle prints COLD 0 0. */
        printf("COLD %u %u\n", view.manifest_len, view.image_len);
        snprintf(got, sizeof(got), "AB_OK");
    } else {
        printf("GOT %s\n", app_bundle_refusal_name(rc));
        snprintf(got, sizeof(got), "%s", app_bundle_refusal_name(rc));
    }

    int status = 0;
    if (argc == 3 && strcmp(got, argv[2]) != 0) {
        fprintf(stderr, "expected %s, got %s (%s)\n", argv[2], got, argv[1]);
        status = 1;
    }
    free(buf);
    return status;
}
