//go:build !android

package main

import "errors"

// The mode "openvpn" is for the phone only (see ovpnstack_android.go): on a computer OpenVPN has an adapter of its own.
func startOpenVPN(*config) (dialFunc, func(), error) {
	return nil, nil, errors.New("the mode openvpn is for Android only")
}
