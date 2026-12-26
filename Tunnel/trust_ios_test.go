//go:build ios

package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	_ "embed"
	"encoding/pem"
	"math/big"
	"testing"
	"time"
)

//go:embed testdata/example-chain.pem
var systemChainPEM []byte

func TestIOSSystemCertificateChain(t *testing.T) {
	block, rest := pem.Decode(systemChainPEM)
	if block == nil {
		t.Fatal("missing certificate chain fixture")
	}
	leaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatal(err)
	}
	intermediates := x509.NewCertPool()
	if !intermediates.AppendCertsFromPEM(rest) {
		t.Fatal("missing intermediate certificates")
	}
	chains, err := leaf.Verify(x509.VerifyOptions{
		DNSName:       "example.com",
		Intermediates: intermediates,
		CurrentTime:   leaf.NotBefore.Add(time.Hour),
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(chains) == 0 || len(chains[0]) < 2 || !bytes.Equal(chains[0][0].Raw, leaf.Raw) {
		t.Fatal("system verification returned the wrong certificate chain")
	}
}

func TestIOSSystemTrustRejectsUnknownCertificate(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	certificate := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		DNSNames:     []string{"jessi-trust-test.invalid"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, certificate, certificate, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	untrusted, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := untrusted.Verify(x509.VerifyOptions{DNSName: certificate.DNSNames[0]}); err == nil {
		t.Fatal("system verification accepted an untrusted certificate")
	}
}
