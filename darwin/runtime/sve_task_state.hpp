// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/cpu_state.hpp"
#include "uml_darwin_abi.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <span>

namespace uml::runtime::sve {

namespace arm64 = ::uml::cpu::arm64;

/*
 * The predicate state of an arm64 task that executes SVE outside streaming
 * mode (cpu/arm64/detail/sm0_vector.hpp), between its entries.
 *
 * The guest kernel knows no SVE, so it neither saves P0-P15 and FFR nor has a
 * field for them; Z0-Z31 are V0-V31, which it handles. The host keeps them
 * in the task's own register block, in the 48 bytes of compat_tls: every
 * other user of that field is an x86 or AArch32 task, and the kernel only
 * copies it with the block (fork, clone) and zeroes it (exec). The state thus
 * follows its task from vCPU to vCPU, and a task that never sets a predicate
 * keeps the zeros it started with.
 *
 *   words 0-3: P0-P15, sixteen bits each, P0 lowest;
 *   word 4:    FFR in bits 0-15, the PC of the exit in bits 16-63;
 *   word 5:    bit 63 set, the SP of the exit below it.
 *
 * A block whose word 5 is zero holds no state: every predicate is zero.
 *
 * As native arm64 Linux has it, a system call leaves the predicates zero, a
 * signal handler starts with zero, and rt_sigreturn restores what the signal
 * interrupted. The kernel builds the signal frame and does not say so; an
 * entry whose PC and SP are not those of the exit, with a frame at SP that
 * holds those of the exit, is a handler's first. The state then waits in the
 * last 64 bytes of the frame's __reserved area, which the kernel zeroes, past
 * the terminator that ends its records for every reader.
 */

/* struct rt_sigframe of arm64 Linux: siginfo, then ucontext. */
inline constexpr std::uint64_t frame_sp_offset = 560;
inline constexpr std::uint64_t frame_pc_offset = 568;
inline constexpr std::uint64_t frame_records_offset = 592;
inline constexpr std::uint64_t frame_records_size = 4096;
inline constexpr std::uint64_t frame_state_size = 64;
inline constexpr std::uint64_t frame_state_offset =
	frame_records_offset + frame_records_size - frame_state_size;
/* Signals delivered at one kernel exit that nest before the first handler
 * runs, one frame each. */
inline constexpr unsigned frame_search_limit = 32;

inline constexpr std::uint64_t live_bit = std::uint64_t{1} << 63U;
inline constexpr std::uint64_t pc_mask = (std::uint64_t{1} << 48U) - 1U;
/* Marks the host's record in a signal frame: "umlSVEp1". */
inline constexpr std::uint64_t frame_magic = 0x3170'4556'536c'6d75ULL;

struct State final {
	std::array<std::uint16_t, 16> predicates{};
	std::uint16_t ffr{};
};

struct FrameState final {
	std::uint64_t magic{};
	State state{};
	std::array<std::byte, 22> reserved{};
};
static_assert(sizeof(FrameState) == frame_state_size);

using Block = darwin_uml_abi_u64[DARWIN_UML_COMPAT_TLS_COUNT][2];
static_assert(sizeof(Block) == 48);

[[nodiscard]] inline std::uint64_t mark(const Block &block) noexcept
{
	return block[2][1];
}

inline void store(Block &block, const State &state, std::uint64_t pc,
	std::uint64_t sp) noexcept
{
	static_assert(sizeof(state.predicates) == 32);
	std::memcpy(&block[0][0], state.predicates.data(), 32);
	block[2][0] = (pc << 16U) | state.ffr;
	block[2][1] = live_bit | sp;
}

[[nodiscard]] inline State load(const Block &block) noexcept
{
	State state;
	std::memcpy(state.predicates.data(), &block[0][0], 32);
	state.ffr = static_cast<std::uint16_t>(block[2][0]);
	return state;
}

/* Whether a register block was left at this PC and SP. */
[[nodiscard]] inline bool left_at(const Block &block, std::uint64_t pc,
	std::uint64_t sp) noexcept
{
	return block[2][0] >> 16U == (pc & pc_mask) &&
		(block[2][1] | live_bit) == (sp | live_bit);
}

template<class Memory, class T>
[[nodiscard]] bool read_guest(Memory &memory, std::uint64_t address, T &value)
{
	return memory.read(address,
		std::as_writable_bytes(std::span{&value, std::size_t{1}}));
}

/* Whether the kernel's records in the frame at `frame` end before the host's
 * record begins. */
template<class Memory>
[[nodiscard]] bool frame_has_room(Memory &memory, std::uint64_t frame)
{
	for (std::uint64_t offset = 0;
	     offset + 16U <= frame_records_size - frame_state_size;) {
		std::array<std::uint32_t, 2> head{};
		if (!read_guest(memory, frame + frame_records_offset + offset, head))
			return false;
		if (head[0] == 0U)
			return true;
		if (head[1] == 0U || head[1] % 16U != 0U)
			return false;
		offset += head[1];
	}
	return false;
}

/* Puts the state into the signal frame that interrupted it, if the entry is
 * the first of a signal handler. Returns whether it is. A frame without room,
 * or one that cannot be written, loses the state, which rt_sigreturn then
 * restores as zero. */
template<class Memory>
[[nodiscard]] bool move_to_signal_frame(const Block &block, std::uint64_t sp,
	Memory &memory)
{
	auto frame = sp;
	for (unsigned depth = 0; depth < frame_search_limit; ++depth) {
		std::array<std::uint64_t, 2> saved{};
		if (frame % 16U != 0U ||
		    !read_guest(memory, frame + frame_sp_offset, saved))
			return false;
		static_assert(frame_pc_offset == frame_sp_offset + 8U);
		if (left_at(block, saved[1], saved[0])) {
			if (frame_has_room(memory, frame)) {
				const FrameState record{frame_magic, load(block), {}};
				(void)memory.write(frame + frame_state_offset,
					std::as_bytes(std::span{&record, std::size_t{1}}));
			}
			return true;
		}
		/* A signal that interrupted the entry of another handler. */
		if (saved[0] == frame)
			return false;
		frame = saved[0];
	}
	return false;
}

/* The state at an entry with PSTATE.SM clear, into `cpu`; mark() of the block
 * or cpu.sve_live is not zero. `memory` is only used when the block has
 * state and the entry is elsewhere than the exit. */
template<class Memory>
void enter(arm64::CpuState &cpu, Block &block, Memory &&memory)
{
	cpu.clear_sve_predicates();
	if (mark(block) == 0U)
		return;
	if (!left_at(block, cpu.pc, cpu.sp) &&
	    move_to_signal_frame(block, cpu.sp, memory())) {
		std::memset(&block, 0, sizeof(block));
		return;
	}
	const auto state = load(block);
	cpu.sve_predicates = state.predicates;
	cpu.sve_ffr = state.ffr;
	cpu.note_sve_predicates();
}

/* The state at an exit other than a system call, with `pc` and `sp` as the
 * kernel gets them; mark() of the block or cpu.sve_live is not zero. */
inline void leave(const arm64::CpuState &cpu, Block &block) noexcept
{
	if (cpu.sve_live != 0U)
		store(block, {cpu.sve_predicates, cpu.sve_ffr}, cpu.pc, cpu.sp);
	else
		std::memset(&block, 0, sizeof(block));
}

/* rt_sigreturn with the frame at `sp`: the state the signal interrupted, at
 * the PC and SP the kernel takes from the frame, or none. The frame is the
 * task's own memory, and holds only registers it may set at will. */
template<class Memory>
void return_from_signal(Block &block, std::uint64_t sp, Memory &memory)
{
	std::memset(&block, 0, sizeof(block));
	FrameState record{};
	std::array<std::uint64_t, 2> saved{};
	if (sp % 16U != 0U ||
	    !read_guest(memory, sp + frame_state_offset, record) ||
	    record.magic != frame_magic || !frame_has_room(memory, sp) ||
	    !read_guest(memory, sp + frame_sp_offset, saved))
		return;
	store(block, record.state, saved[1], saved[0]);
}

} // namespace uml::runtime::sve
