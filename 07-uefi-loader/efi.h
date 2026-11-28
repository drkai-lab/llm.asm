/* ============================================================================
 * efi.h — Minimal UEFI type/protocol definitions for the asm-llm UEFI loader.
 *
 * Hand-written from the UEFI specification (2.x). Only what the loader uses.
 * All EFI API functions use the Microsoft x64 calling convention; the
 * function-pointer types below carry __attribute__((ms_abi)) so call sites
 * are compiled correctly while the loader's own code stays System V.
 * ==========================================================================*/
#ifndef ASMLLM_EFI_H
#define ASMLLM_EFI_H

#include <stdint.h>
#include <stddef.h>

typedef uint16_t CHAR16;
typedef void *EFI_HANDLE;
typedef uint64_t EFI_STATUS;
typedef uint64_t EFI_PHYSICAL_ADDRESS;
typedef uint64_t EFI_VIRTUAL_ADDRESS;

#define EFI_SUCCESS 0

typedef struct {
    uint32_t Data1;
    uint16_t Data2;
    uint16_t Data3;
    uint8_t Data4[8];
} EFI_GUID;

#define MSABI __attribute__((ms_abi))

/* --- Memory ------------------------------------------------------------- */
typedef enum {
    AllocateAnyPages,
    AllocateMaxAddress,
    AllocateAddress
} EFI_ALLOCATE_TYPE;

typedef enum {
    EfiReservedMemoryType,
    EfiLoaderCode,
    EfiLoaderData,
    EfiBootServicesCode,
    EfiBootServicesData,
    EfiRuntimeServicesCode,
    EfiRuntimeServicesData,
    EfiConventionalMemory,
    EfiUnusableMemory,
    EfiACPIReclaimMemory,
    EfiACPIMemoryNVS,
    EfiMemoryMappedIO,
    EfiMemoryMappedIOPortSpace,
    EfiPalCode,
    EfiPersistentMemory,
    EfiMaxMemoryType
} EFI_MEMORY_TYPE;

typedef struct {
    uint32_t Type;
    uint32_t Pad;
    EFI_PHYSICAL_ADDRESS PhysicalStart;
    EFI_VIRTUAL_ADDRESS VirtualStart;
    uint64_t NumberOfPages;
    uint64_t Attribute;
} EFI_MEMORY_DESCRIPTOR;

/* --- Simple Text Output --------------------------------------------------- */
typedef struct EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL {
    void *Reset;
    EFI_STATUS (MSABI *OutputString)(void *This, const CHAR16 *String);
    void *TestString;
    void *QueryMode;
    void *SetMode;
    void *SetAttribute;
    void *ClearScreen;
    void *SetCursorPosition;
    void *EnableCursor;
    uint32_t Mode;
} EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL;

/* --- Boot Services -------------------------------------------------------- */
typedef struct EFI_BOOT_SERVICES {
    char Hdr[24];
    void *RaiseTPL;                                             /* 24 */
    void *RestoreTPL;                                           /* 32 */
    EFI_STATUS (MSABI *AllocatePages)(EFI_ALLOCATE_TYPE Type,
                                      EFI_MEMORY_TYPE MemoryType,
                                      uint64_t Pages,
                                      EFI_PHYSICAL_ADDRESS *Memory); /* 40 */
    EFI_STATUS (MSABI *FreePages)(EFI_PHYSICAL_ADDRESS Memory,
                                  uint64_t Pages);              /* 48 */
    EFI_STATUS (MSABI *GetMemoryMap)(uint64_t *MemoryMapSize,
                                     EFI_MEMORY_DESCRIPTOR *MemoryMap,
                                     uint64_t *MapKey,
                                     uint64_t *DescriptorSize,
                                     uint32_t *DescriptorVersion); /* 56 */
    EFI_STATUS (MSABI *AllocatePool)(EFI_MEMORY_TYPE PoolType,
                                     uint64_t Size, void **Buffer); /* 64 */
    EFI_STATUS (MSABI *FreePool)(void *Buffer);                 /* 72 */
    void *CreateEvent;                                          /* 80 */
    void *SetTimer;                                             /* 88 */
    void *WaitForEvent;                                         /* 96 */
    void *SignalEvent;                                          /* 104 */
    void *CloseEvent;                                           /* 112 */
    void *CheckEvent;                                           /* 120 */
    void *InstallProtocolInterface;                             /* 128 */
    void *ReinstallProtocolInterface;                           /* 136 */
    void *UninstallProtocolInterface;                           /* 144 */
    EFI_STATUS (MSABI *HandleProtocol)(EFI_HANDLE Handle,
                                       const EFI_GUID *Protocol,
                                       void **Interface);       /* 152 */
    void *Reserved;                                             /* 160 */
    void *RegisterProtocolNotify;                               /* 168 */
    void *LocateHandle;                                         /* 176 */
    void *LocateDevicePath;                                     /* 184 */
    void *InstallConfigurationTable;                            /* 192 */
    void *LoadImage;                                            /* 200 */
    void *StartImage;                                           /* 208 */
    void *Exit;                                                 /* 216 */
    void *UnloadImage;                                          /* 224 */
    EFI_STATUS (MSABI *ExitBootServices)(EFI_HANDLE ImageHandle,
                                         uint64_t MapKey);      /* 232 */
    void *GetNextMonotonicCount;                                /* 240 */
    EFI_STATUS (MSABI *Stall)(uint64_t Microseconds);           /* 248 */
    EFI_STATUS (MSABI *SetWatchdogTimer)(uint64_t Timeout,
                                         uint64_t WatchdogCode,
                                         uint64_t DataSize,
                                         const CHAR16 *WatchdogData); /* 256 */
    void *ConnectController;                                    /* 264 */
    void *DisconnectController;                                 /* 272 */
    void *OpenProtocol;                                         /* 280 */
    void *CloseProtocol;                                        /* 288 */
    void *OpenProtocolInformation;                              /* 296 */
    void *ProtocolsPerHandle;                                   /* 304 */
    void *LocateHandleBuffer;                                   /* 312 */
    EFI_STATUS (MSABI *LocateProtocol)(const EFI_GUID *Protocol,
                                       void *Registration,
                                       void **Interface);       /* 320 */
} EFI_BOOT_SERVICES;

/* --- System Table --------------------------------------------------------- */
typedef struct EFI_SYSTEM_TABLE {
    char Hdr[24];
    CHAR16 *FirmwareVendor;
    uint32_t FirmwareRevision;
    uint32_t Pad0;
    EFI_HANDLE ConsoleInHandle;
    void *ConIn;
    EFI_HANDLE ConsoleOutHandle;
    EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL *ConOut;
    EFI_HANDLE StandardErrorHandle;
    void *StdErr;
    void *RuntimeServices;
    EFI_BOOT_SERVICES *BootServices;
    uint64_t NumberOfTableEntries;
    void *ConfigurationTable;
} EFI_SYSTEM_TABLE;

/* --- Loaded Image ----------------------------------------------------------- */
typedef struct EFI_LOADED_IMAGE_PROTOCOL {
    uint32_t Revision;
    uint32_t Pad0;
    EFI_HANDLE ParentHandle;
    EFI_SYSTEM_TABLE *SystemTable;
    EFI_HANDLE DeviceHandle;
    void *FilePath;
    void *Reserved;
    uint32_t LoadOptionsSize;
    uint32_t Pad1;
    void *LoadOptions;
    void *ImageBase;
    uint64_t ImageSize;
    uint32_t ImageCodeType;
    uint32_t ImageDataType;
    void *Unload;
} EFI_LOADED_IMAGE_PROTOCOL;

/* --- Simple File System / File --------------------------------------------- */
typedef struct EFI_FILE_PROTOCOL EFI_FILE_PROTOCOL;

typedef struct {
    uint64_t Size;
    uint64_t FileSize;
    uint64_t PhysicalSize;
    char CreateTime[16];
    char LastAccessTime[16];
    char ModificationTime[16];
    uint64_t Attribute;
    CHAR16 FileName[1];
} EFI_FILE_INFO;

#define EFI_FILE_MODE_READ 0x0000000000000001ULL
#define EFI_FILE_DIRECTORY 0x0000000000000010ULL

struct EFI_FILE_PROTOCOL {
    uint64_t Revision;
    EFI_STATUS (MSABI *Open)(EFI_FILE_PROTOCOL *This,
                             EFI_FILE_PROTOCOL **NewHandle,
                             const CHAR16 *FileName,
                             uint64_t OpenMode, uint64_t Attributes);
    EFI_STATUS (MSABI *Close)(EFI_FILE_PROTOCOL *This);
    void *Delete;
    EFI_STATUS (MSABI *Read)(EFI_FILE_PROTOCOL *This,
                             uint64_t *BufferSize, void *Buffer);
    EFI_STATUS (MSABI *Write)(EFI_FILE_PROTOCOL *This,
                              uint64_t *BufferSize, const void *Buffer);
    void *GetPosition;
    EFI_STATUS (MSABI *SetPosition)(EFI_FILE_PROTOCOL *This,
                                    uint64_t Position);
    EFI_STATUS (MSABI *GetInfo)(EFI_FILE_PROTOCOL *This,
                                const EFI_GUID *InformationType,
                                uint64_t *BufferSize, void *Buffer);
    void *SetInfo;
    EFI_STATUS (MSABI *Flush)(EFI_FILE_PROTOCOL *This);
};

typedef struct EFI_SIMPLE_FILE_SYSTEM_PROTOCOL {
    uint64_t Revision;
    EFI_STATUS (MSABI *OpenVolume)(void *This, EFI_FILE_PROTOCOL **Root);
} EFI_SIMPLE_FILE_SYSTEM_PROTOCOL;

/* --- Graphics Output --------------------------------------------------------- */
typedef struct {
    uint32_t RedMask;
    uint32_t GreenMask;
    uint32_t BlueMask;
    uint32_t ReservedMask;
} EFI_PIXEL_BITMASK;

typedef struct {
    uint32_t Version;
    uint32_t HorizontalResolution;
    uint32_t VerticalResolution;
    uint32_t PixelFormat;
    EFI_PIXEL_BITMASK PixelInformation;
    uint32_t PixelsPerScanLine;
} EFI_GRAPHICS_OUTPUT_MODE_INFORMATION;

typedef struct {
    uint32_t MaxMode;
    uint32_t Mode;
    EFI_GRAPHICS_OUTPUT_MODE_INFORMATION *Info;
    uint64_t SizeOfInfo;
    EFI_PHYSICAL_ADDRESS FrameBufferBase;
    uint64_t FrameBufferSize;
} EFI_GRAPHICS_OUTPUT_PROTOCOL_MODE;

typedef struct EFI_GRAPHICS_OUTPUT_PROTOCOL {
    void *QueryMode;
    void *SetMode;
    void *Blt;
    EFI_GRAPHICS_OUTPUT_PROTOCOL_MODE *Mode;
} EFI_GRAPHICS_OUTPUT_PROTOCOL;

#define PixelRedGreenBlueReserved8BitPerColor 0
#define PixelBlueGreenRedReserved8BitPerColor 1
#define PixelBitMask 2
#define PixelBltOnly 3

/* --- GUIDs ------------------------------------------------------------------- */
#define EFI_LOADED_IMAGE_PROTOCOL_GUID \
    { 0x5B1B31A1, 0x9562, 0x11d2, { 0x8E, 0x3F, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B } }
#define EFI_SIMPLE_FILE_SYSTEM_PROTOCOL_GUID \
    { 0x964e5b22, 0x6459, 0x11d2, { 0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b } }
#define EFI_FILE_INFO_GUID \
    { 0x09576e92, 0x6d3f, 0x11d2, { 0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b } }
#define EFI_GRAPHICS_OUTPUT_PROTOCOL_GUID \
    { 0x9042a9de, 0x23dc, 0x4a38, { 0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a } }

#endif /* ASMLLM_EFI_H */
