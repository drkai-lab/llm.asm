/* Check a Broadcom NVRAM text blob for the T100TAL board keys.
 * The file is not committed. Pass its path on the command line. */
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv)
{
    FILE *f;
    char line[512];
    int manfid = 0, board = 0, chip = 0;
    if (argc != 2) {
        fprintf(stderr, "usage: nvram_check <file>\n");
        return 2;
    }
    f = fopen(argv[1], "r");
    if (!f) {
        perror(argv[1]);
        return 2;
    }
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, "manfid=0x2d0", 12) == 0)
            manfid = 1;
        if (strncmp(line, "boardtype=0x0653", 16) == 0)
            board = 1;
        if (strstr(line, "AP6234"))
            chip = 1;
    }
    fclose(f);
    if (manfid && board && chip) {
        printf("PASS nvram manfid 0x2d0 boardtype 0x0653 AP6234\n");
        return 0;
    }
    printf("FAIL nvram manfid=%d boardtype=%d AP6234=%d\n", manfid, board, chip);
    return 1;
}
