// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_ports_result_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="M132, B1-061 (v1.242): the answer of add_port_element and delete_port_element is a success only when every asked set was changed, in IPv4 and IPv6; a failure names set and family and does not stop the rest; a set or port that is already absent is a success. In-memory calls only: no firewall change."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/nftables"
)

func TestChangePortSets_Result(t *testing.T) {
	v4 := &nftables.Table{Name: "nftban", Family: nftables.TableFamilyIPv4}
	v6 := &nftables.Table{Name: "nftban", Family: nftables.TableFamilyIPv6}
	key := func(tb *nftables.Table, set string) string {
		if tb == v4 {
			return "IPv4 " + set
		}
		return "IPv6 " + set
	}
	both := []string{"tcp_ports_in", "udp_ports_in"}
	for _, c := range []struct {
		name             string
		sets             []string
		noRead, noWrite  string // "family set" that fails; "*" fails all
		absent           bool
		success          bool
		changed          int
		named, writeSeen []string
	}{
		{name: "all changed", sets: both, success: true, changed: 4},
		{name: "IPv4 write fails", sets: both[:1], noWrite: "IPv4 tcp_ports_in", changed: 1, named: []string{"IPv4 tcp_ports_in"}, writeSeen: []string{"IPv6 tcp_ports_in"}},
		{name: "IPv6 write fails", sets: both[:1], noWrite: "IPv6 tcp_ports_in", changed: 1, named: []string{"IPv6 tcp_ports_in"}, writeSeen: []string{"IPv4 tcp_ports_in"}},
		{name: "both writes fail", sets: both[:1], noWrite: "*", named: []string{"IPv4 tcp_ports_in", "IPv6 tcp_ports_in"}},
		{name: "IPv4 set not readable, IPv6 is tried", sets: both[:1], noRead: "IPv4 tcp_ports_in", changed: 1, named: []string{"IPv4 tcp_ports_in"}, writeSeen: []string{"IPv6 tcp_ports_in"}},
		{name: "protocol both, one set fails", sets: both, noWrite: "IPv6 udp_ports_in", changed: 3, named: []string{"IPv6 udp_ports_in"}, writeSeen: []string{"IPv4 udp_ports_in"}},
		{name: "sets are absent", sets: both, absent: true, success: true},
	} {
		t.Run(c.name, func(t *testing.T) {
			tableOf := map[*nftables.Set]string{}
			var seen []string
			get := func(tb *nftables.Table, set string) (*nftables.Set, error) {
				k := key(tb, set)
				if c.noRead == k {
					return nil, errors.New("no answer")
				}
				if c.absent {
					return nil, nil
				}
				s := &nftables.Set{Name: set, Table: tb}
				tableOf[s] = k
				return s, nil
			}
			write := func(s *nftables.Set, ports []int) error {
				k := tableOf[s]
				if c.noWrite == "*" || c.noWrite == k {
					return errors.New("refused")
				}
				seen = append(seen, k)
				return nil
			}
			changed, failed := changePortSets("test", c.sets, v4, v6, get, write, []int{8080})
			r := portChangeResponse("deleted", changed, failed, map[string]any{"ports": []int{8080}})
			if r.Success != c.success || changed != c.changed || len(failed) != len(c.named) {
				t.Fatalf("success=%v changed=%d failed=%v, want %v %d %v", r.Success, changed, failed, c.success, c.changed, c.named)
			}
			if d, ok := r.Data.(map[string]any); !ok || d["deleted"] != c.changed {
				t.Errorf("data: %v", r.Data)
			}
			for _, n := range c.named {
				if !strings.Contains(r.Error, n) {
					t.Errorf("the error does not name %q: %s", n, r.Error)
				}
			}
			for _, n := range c.writeSeen {
				if !strings.Contains(strings.Join(seen, ","), n) {
					t.Errorf("%s was not tried: %v", n, seen)
				}
			}
		})
	}
}
