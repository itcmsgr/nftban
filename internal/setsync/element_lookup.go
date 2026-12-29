// =============================================================================
// NFTBan v1.242 - one element of a hash set
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/element_lookup"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="Asks the kernel for one element of a hash set. A timed ban read the whole set to find one address, so its time grew with the number of bans."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="CAP_NET_ADMIN"
// =============================================================================

package setsync

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/google/nftables"
	"github.com/mdlayher/netlink"
	"golang.org/x/sys/unix"
)

// lookupConn opens the netlink connection of lookupHashElement. m.dialLookup is for tests only.
func (m *NFTManager) lookupConn() (*netlink.Conn, error) {
	if m.dialLookup != nil {
		return m.dialLookup()
	}
	return netlink.Dial(unix.NETLINK_NETFILTER, nil)
}

// lookupHashElement returns the element with this key as the only entry, with its timeout and its
// remaining time, or nothing when the kernel says that the set does not hold it (an expired element is
// not held). Every other outcome is an error: "not known" must never be read as "not there".
//
// The kernel answers ENOENT for an absent element, an absent set and an absent table. So after an
// ENOENT the set itself is asked for; only a set that is there makes the element absent.
func (m *NFTManager) lookupHashElement(set *nftables.Set, key []byte) ([]nftables.SetElement, error) {
	conn, err := m.lookupConn()
	if err != nil {
		return nil, fmt.Errorf("netlink: %w", err)
	}
	defer func() { _ = conn.Close() }()
	return lookupElementOn(conn, set, key)
}

// lookupElementOn is lookupHashElement on an open connection, for many keys one after the other.
func lookupElementOn(conn *netlink.Conn, set *nftables.Set, key []byte) ([]nftables.SetElement, error) {
	reply, err := lookupRequest(conn, set, unix.NFT_MSG_GETSETELEM, func(ae *netlink.AttributeEncoder) {
		ae.String(unix.NFTA_SET_ELEM_LIST_TABLE, set.Table.Name)
		ae.String(unix.NFTA_SET_ELEM_LIST_SET, set.Name)
		ae.Nested(unix.NFTA_SET_ELEM_LIST_ELEMENTS, func(list *netlink.AttributeEncoder) error {
			list.Nested(unix.NFTA_LIST_ELEM, func(el *netlink.AttributeEncoder) error {
				el.Nested(unix.NFTA_SET_ELEM_KEY, func(k *netlink.AttributeEncoder) error {
					k.Bytes(unix.NFTA_DATA_VALUE, key)
					return nil
				})
				return nil
			})
			return nil
		})
	})
	if errors.Is(err, os.ErrNotExist) {
		sets, serr := lookupRequest(conn, set, unix.NFT_MSG_GETSET, func(ae *netlink.AttributeEncoder) {
			ae.String(unix.NFTA_SET_TABLE, set.Table.Name)
			ae.String(unix.NFTA_SET_NAME, set.Name)
		})
		if serr != nil {
			return nil, fmt.Errorf("look for the set: %w", serr)
		}
		if len(sets) == 0 {
			return nil, errors.New("the kernel did not answer whether the set is there")
		}
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var found []nftables.SetElement
	for _, msg := range reply {
		if len(msg.Data) < 4 {
			return nil, errors.New("short answer of the kernel")
		}
		els, err := decodeHashElements(msg.Data[4:])
		if err != nil {
			return nil, err
		}
		found = append(found, els...)
	}
	if len(found) != 1 || !bytes.Equal(found[0].Key, key) {
		return nil, fmt.Errorf("the kernel answered with %d elements, not with the one asked for", len(found))
	}
	return found, nil
}

// lookupRequest sends one request about set (never a dump) and returns the answer.
func lookupRequest(conn *netlink.Conn, set *nftables.Set, msgType int, attrs func(*netlink.AttributeEncoder)) ([]netlink.Message, error) {
	ae := netlink.NewAttributeEncoder()
	ae.ByteOrder = binary.BigEndian
	attrs(ae)
	data, err := ae.Encode()
	if err != nil {
		return nil, err
	}
	return conn.Execute(netlink.Message{
		Header: netlink.Header{
			Type:  netlink.HeaderType(unix.NFNL_SUBSYS_NFTABLES<<8 | msgType),
			Flags: netlink.Request,
		},
		Data: append([]byte{byte(set.Table.Family), unix.NFNETLINK_V0, 0, 0}, data...),
	})
}

// decodeHashElements reads key, timeout and remaining time of the elements in one answer.
func decodeHashElements(data []byte) ([]nftables.SetElement, error) {
	ad, err := netlink.NewAttributeDecoder(data)
	if err != nil {
		return nil, err
	}
	var out []nftables.SetElement
	for ad.Next() {
		if ad.Type() != unix.NFTA_SET_ELEM_LIST_ELEMENTS {
			continue
		}
		ad.Nested(func(list *netlink.AttributeDecoder) error {
			for list.Next() {
				var e nftables.SetElement
				list.Nested(func(el *netlink.AttributeDecoder) error {
					el.ByteOrder = binary.BigEndian
					for el.Next() {
						switch el.Type() {
						case unix.NFTA_SET_ELEM_KEY:
							el.Nested(func(k *netlink.AttributeDecoder) error {
								for k.Next() {
									if k.Type() == unix.NFTA_DATA_VALUE {
										e.Key = k.Bytes()
									}
								}
								return nil
							})
						case unix.NFTA_SET_ELEM_TIMEOUT:
							e.Timeout = time.Duration(el.Uint64()) * time.Millisecond // #nosec G115 -- a kernel lifetime
						case unix.NFTA_SET_ELEM_EXPIRATION:
							e.Expires = time.Duration(el.Uint64()) * time.Millisecond // #nosec G115 -- a kernel lifetime
						}
					}
					return nil
				})
				out = append(out, e)
			}
			return nil
		})
	}
	return out, ad.Err()
}
