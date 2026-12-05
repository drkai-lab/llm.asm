#ifndef _MACHINE_BUS_H_
#define _MACHINE_BUS_H_
#include <sys/types.h>
typedef void *bus_space_tag_t;
typedef volatile uint8_t *bus_space_handle_t;
typedef uint64_t bus_addr_t;
typedef uint64_t bus_size_t;
typedef void *bus_dma_tag_t;
typedef struct bus_dma_segment {
    bus_addr_t ds_addr;
    bus_size_t ds_len;
} bus_dma_segment_t;
struct bus_dmamap {
    int dm_nsegs;
    bus_size_t dm_mapsize;
    void *dm_virt;
    struct bus_dma_segment dm_segs[32];
};
typedef struct bus_dmamap *bus_dmamap_t;
#define BUS_DMA_NOWAIT 1
#define BUS_DMA_WAITOK 2
#define BUS_DMA_ALLOCNOW 4
#define BUS_DMA_READ 8
#define BUS_DMA_WRITE 16
#define BUS_DMA_COHERENT 32
#define BUS_DMA_64BIT 64
#define BUS_DMA_ZERO 128
#define BUS_SPACE_BARRIER_READ 1
#define BUS_SPACE_BARRIER_WRITE 2
#define BUS_SPACE_MAP_LINEAR 0
static inline uint32_t bus_space_read_4(bus_space_tag_t t, bus_space_handle_t h, bus_size_t o) {
    (void)t; return *(volatile uint32_t *)(h + o);
}
static inline void bus_space_write_4(bus_space_tag_t t, bus_space_handle_t h, bus_size_t o, uint32_t v) {
    (void)t; *(volatile uint32_t *)(h + o) = v;
}
static inline void bus_space_write_1(bus_space_tag_t t, bus_space_handle_t h, bus_size_t o, uint8_t v) {
    (void)t; *(volatile uint8_t *)(h + o) = v;
}
static inline uint8_t bus_space_read_1(bus_space_tag_t t, bus_space_handle_t h, bus_size_t o) {
    (void)t; return *(volatile uint8_t *)(h + o);
}
static inline void bus_space_write_2(bus_space_tag_t t, bus_space_handle_t h, bus_size_t o, uint16_t v) {
    (void)t; *(volatile uint16_t *)(h + o) = v;
}
static inline uint16_t bus_space_read_2(bus_space_tag_t t, bus_space_handle_t h, bus_size_t o) {
    (void)t; return *(volatile uint16_t *)(h + o);
}
static inline void bus_space_barrier(bus_space_tag_t t, bus_space_handle_t h, bus_size_t o, bus_size_t l, int f) {
    (void)t; (void)h; (void)o; (void)l; (void)f; __asm__ volatile("mfence" ::: "memory");
}
int bus_dmamap_create(bus_dma_tag_t, bus_size_t, int, bus_size_t, bus_size_t, int, bus_dmamap_t *);
void bus_dmamap_destroy(bus_dma_tag_t, bus_dmamap_t);
int bus_dmamap_load(bus_dma_tag_t, bus_dmamap_t, void *, bus_size_t, void *, int);
int bus_dmamap_load_mbuf(bus_dma_tag_t, bus_dmamap_t, void *, int);
void bus_dmamap_unload(bus_dma_tag_t, bus_dmamap_t);
void bus_dmamap_sync(bus_dma_tag_t, bus_dmamap_t, bus_size_t, bus_size_t, int);
int bus_dmamem_alloc(bus_dma_tag_t, bus_size_t, bus_size_t, bus_size_t, struct bus_dma_segment *, int, int *, int);
void bus_dmamem_free(bus_dma_tag_t, struct bus_dma_segment *, int);
int bus_dmamem_map(bus_dma_tag_t, struct bus_dma_segment *, int, size_t, caddr_t *, int);
void bus_dmamem_unmap(bus_dma_tag_t, void *, size_t);
#define BUS_DMASYNC_PREREAD 1
#define BUS_DMASYNC_POSTREAD 2
#define BUS_DMASYNC_PREWRITE 4
#define BUS_DMASYNC_POSTWRITE 8
#endif
