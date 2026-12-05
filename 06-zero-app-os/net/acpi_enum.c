/* Walk the ACPI namespace with lai and print a few _HID / _CRS values.
 * HID 80860F14 is the Bay Trail SDHCI. QEMU's DSDT does not contain it. */
#include <stdint.h>
#include <string.h>
#include <acpispec/tables.h>
#include <lai/core.h>
#include <lai/internal-exec.h>

extern uint64_t g_acpi_rsdp;
extern uint64_t g_efi_systab;
extern uint64_t g_sdhci_base;
extern int printf(const char *, ...);

static void eisa_id(uint32_t id, char *out)
{
    static const char H[] = "0123456789ABCDEF";
    id = (id << 24) | ((id << 8) & 0xff0000u) | ((id >> 8) & 0xff00u) | (id >> 24);
    out[0] = (char)('@' + ((id >> 26) & 0x1f));
    out[1] = (char)('@' + ((id >> 21) & 0x1f));
    out[2] = (char)('@' + ((id >> 16) & 0x1f));
    out[3] = H[(id >> 12) & 0xf];
    out[4] = H[(id >> 8) & 0xf];
    out[5] = H[(id >> 4) & 0xf];
    out[6] = H[id & 0xf];
    out[7] = 0;
}

static void hid_text(lai_variable_t *var, char *out, int cap)
{
    out[0] = 0;
    if (!var || cap < 8)
        return;
    if (var->type == LAI_STRING && var->string_ptr && var->string_ptr->content) {
        int i = 0;
        const char *s = var->string_ptr->content;
        while (s[i] && i + 1 < cap) {
            out[i] = s[i];
            i++;
        }
        out[i] = 0;
        return;
    }
    if (var->type == LAI_INTEGER)
        eisa_id((uint32_t)var->integer, out);
}

static int eval_int(lai_nsnode_t *node, uint64_t *out)
{
    lai_variable_t var = LAI_VAR_INITIALIZER;
    if (!node || lai_eval(&var, node, NULL) != LAI_ERROR_NONE)
        return -1;
    if (var.type != LAI_INTEGER) {
        lai_var_finalize(&var);
        return -1;
    }
    *out = var.integer;
    lai_var_finalize(&var);
    return 0;
}

/* Bounded walk of an ACPI resource template. lai's iterator follows a
 * length that can run off the buffer; this stops at the buffer end. */
static void print_crs(lai_nsnode_t *dev)
{
    lai_nsnode_t *crs_node = lai_ns_get_child(dev, "_CRS");
    lai_variable_t crs = LAI_VAR_INITIALIZER;
    uint8_t *p;
    size_t left;
    int shown = 0;
    if (!crs_node || lai_eval(&crs, crs_node, NULL) != LAI_ERROR_NONE)
        return;
    if (crs.type != LAI_BUFFER || !crs.buffer_ptr || !crs.buffer_ptr->content) {
        lai_var_finalize(&crs);
        return;
    }
    p = crs.buffer_ptr->content;
    left = crs.buffer_ptr->size;
    while (shown < 6 && left >= 1 && p[0] != 0x79) {
        size_t step;
        if (p[0] & 0x80) {
            if (left < 3)
                break;
            step = 3u + (size_t)p[1] + ((size_t)p[2] << 8);
            if (step < 3 || step > left)
                break;
            if (p[0] == 0x81 && step >= 20) {
                uint32_t base = (uint32_t)p[4] | ((uint32_t)p[5] << 8) | ((uint32_t)p[6] << 16) |
                                ((uint32_t)p[7] << 24);
                uint32_t len = (uint32_t)p[16] | ((uint32_t)p[17] << 8) | ((uint32_t)p[18] << 16) |
                               ((uint32_t)p[19] << 24);
                printf("[acpi]   mem %p len %u\n", (void *)(uintptr_t)base, len);
                shown++;
                break;
            } else if (p[0] == 0x86 && step >= 12) {
                uint32_t base = (uint32_t)p[4] | ((uint32_t)p[5] << 8) | ((uint32_t)p[6] << 16) |
                                ((uint32_t)p[7] << 24);
                uint32_t len = (uint32_t)p[8] | ((uint32_t)p[9] << 8) | ((uint32_t)p[10] << 16) |
                               ((uint32_t)p[11] << 24);
                printf("[acpi]   mem %p len %u\n", (void *)(uintptr_t)base, len);
                shown++;
                break;
            } else if (p[0] == 0x89 && step >= 5 && p[4]) {
                printf("[acpi]   irq %u\n", (unsigned)p[5]);
                shown++;
            }
        } else {
            step = 1u + (p[0] & 7u);
            if (step > left)
                break;
            if ((p[0] >> 3) == 0x08 && step >= 8) {
                uint16_t base = (uint16_t)(p[2] | (p[3] << 8));
                printf("[acpi]   io %x len %u\n", base, (unsigned)p[7]);
                shown++;
                break;
            } else if ((p[0] >> 3) == 0x09 && step >= 4) {
                uint16_t base = (uint16_t)(p[1] | ((p[2] & 3) << 8));
                printf("[acpi]   io %x len %u\n", base, (unsigned)p[3]);
                shown++;
                break;
            }
        }
        p += step;
        left -= step;
    }
    printf("[acpi] crs done\n");
}

static int is_sdhci(const char *hid)
{
    return hid && strcmp(hid, "80860F14") == 0;
}

void acpi_bringup(void)
{
    acpi_xsdp_t *rsdp = (acpi_xsdp_t *)(uintptr_t)g_acpi_rsdp;
    struct lai_ns_iterator it;
    lai_nsnode_t *node;
    int printed = 0;
    int saw_sdhci = 0;
    printf("[acpi] RSDP %p EFI %p sdhci_override %p\n",
           (void *)(uintptr_t)g_acpi_rsdp, (void *)(uintptr_t)g_efi_systab,
           (void *)(uintptr_t)g_sdhci_base);
    if (!g_acpi_rsdp) {
        printf("[acpi] no Multiboot2 RSDP tag (qemu -kernel stays on Multiboot1)\n");
        return;
    }
    if (memcmp(rsdp->signature, "RSD PTR ", 8) != 0) {
        printf("[acpi] RSDP signature mismatch\n");
        return;
    }
    printf("[acpi] OEM %c%c%c%c%c%c rev %u RSDT %p\n",
           rsdp->oem[0], rsdp->oem[1], rsdp->oem[2], rsdp->oem[3], rsdp->oem[4], rsdp->oem[5],
           rsdp->revision, (void *)(uintptr_t)rsdp->rsdt);
    if (rsdp->revision)
        printf("[acpi] XSDT %p\n", (void *)(uintptr_t)rsdp->xsdt);
    {
        acpi_header_t *root = NULL;
        int nent = 0;
        int use_xsdt = rsdp->revision && rsdp->xsdt;
        if (use_xsdt)
            root = (acpi_header_t *)(uintptr_t)rsdp->xsdt;
        else if (rsdp->rsdt)
            root = (acpi_header_t *)(uintptr_t)rsdp->rsdt;
        if (root) {
            printf("[acpi] root %c%c%c%c len %u\n", root->signature[0], root->signature[1],
                   root->signature[2], root->signature[3], root->length);
            nent = (int)((root->length - sizeof *root) / (use_xsdt ? 8 : 4));
            if (nent > 12)
                nent = 12;
            for (int i = 0; i < nent; i++) {
                uint64_t ent = use_xsdt ? ((acpi_xsdt_t *)root)->tables[i]
                                        : ((acpi_rsdt_t *)root)->tables[i];
                acpi_header_t *h = (acpi_header_t *)(uintptr_t)ent;
                if (!h)
                    continue;
                printf("[acpi] table %c%c%c%c %p\n", h->signature[0], h->signature[1],
                       h->signature[2], h->signature[3], (void *)(uintptr_t)ent);
            }
        }
    }
    lai_set_acpi_revision(rsdp->revision ? rsdp->revision : 1);
    lai_create_namespace();
    lai_initialize_ns_iterator(&it);
    while ((node = lai_ns_iterate(&it)) != NULL && printed < 16) {
        char path[64];
        char hid[16];
        lai_variable_t hv = LAI_VAR_INITIALIZER;
        lai_nsnode_t *hid_node;
        uint64_t sta = 0x0f;
        char *sp;
        if (lai_ns_get_node_type(node) != LAI_NODETYPE_DEVICE)
            continue;
        sp = lai_stringify_node_path(node);
        path[0] = 0;
        if (sp) {
            int i = 0;
            while (sp[i] && i + 1 < (int)sizeof path) {
                path[i] = sp[i];
                i++;
            }
            path[i] = 0;
        }
        printf("[acpi] dev %s\n", path[0] ? path : "?");
        hid_node = lai_ns_get_child(node, "_HID");
        hid[0] = 0;
        if (hid_node && lai_eval(&hv, hid_node, NULL) == LAI_ERROR_NONE)
            hid_text(&hv, hid, (int)sizeof hid);
        lai_var_finalize(&hv);
        if (is_sdhci(hid) && lai_ns_get_child(node, "_STA")) {
            eval_int(lai_ns_get_child(node, "_STA"), &sta);
            printf("[acpi] %s _HID %s _STA %u\n", path[0] ? path : "?", hid,
                   (unsigned)sta);
        } else
            printf("[acpi] %s _HID %s\n", path[0] ? path : "?", hid[0] ? hid : "-");
        if (strcmp(hid, "PNP0A03") == 0 || is_sdhci(hid))
            print_crs(node);
        if (is_sdhci(hid)) {
            lai_nsnode_t *ps0 = lai_ns_get_child(node, "_PS0");
            lai_nsnode_t *pr0 = lai_ns_get_child(node, "_PR0");
            saw_sdhci = 1;
            printf("[acpi] 80860F14 _PS0 %s _PR0 %s\n", ps0 ? "yes" : "no", pr0 ? "yes" : "no");
            if (ps0 && lai_eval(NULL, ps0, NULL) != LAI_ERROR_NONE)
                printf("[acpi] _PS0 eval failed\n");
            if (pr0) {
                lai_variable_t pkg = LAI_VAR_INITIALIZER;
                if (lai_eval(&pkg, pr0, NULL) == LAI_ERROR_NONE && pkg.type == LAI_PACKAGE &&
                    pkg.pkg_ptr)
                    printf("[acpi] _PR0 package entries %u\n", (unsigned)pkg.pkg_ptr->size);
                lai_var_finalize(&pkg);
            }
        }
        printed++;
    }
    if (!saw_sdhci)
        printf("[acpi] HID 80860F14 is not in this DSDT\n");
}
