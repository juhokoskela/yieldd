//go:build race && arm64

package main

import (
	"testing"

	gvisorsync "gvisor.dev/gvisor/pkg/sync"
)

func TestGVisorRaceCompareAndSwap(t *testing.T) {
	value := uintptr(1)
	if swapped := gvisorsync.RaceUncheckedAtomicCompareAndSwapUintptr(&value, 1, 2); !swapped || value != 2 {
		t.Fatalf("CAS(1, 2) returned %t with value %d, want true and 2", swapped, value)
	}
	if swapped := gvisorsync.RaceUncheckedAtomicCompareAndSwapUintptr(&value, 1, 3); swapped || value != 2 {
		t.Fatalf("CAS(1, 3) returned %t with value %d, want false and 2", swapped, value)
	}
}
