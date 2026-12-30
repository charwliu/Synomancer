// Optional cross-check for pdf-recipient-fixtures.py with gmsm v0.45.7.
// The fixture runner sets the working directory to a disposable key store.
package main

import (
	"bytes"
	"encoding/asn1"
	"os"

	"github.com/emmansun/gmsm/pkcs"
	"github.com/emmansun/gmsm/pkcs7"
	"github.com/emmansun/gmsm/smx509"
)

func must[T any](value T, err error) T {
	check(err)
	return value
}

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func read(name string) []byte        { return must(os.ReadFile(name)) }
func write(name string, data []byte) { check(os.WriteFile("go-"+name+".der", data, 0600)) }

func main() {
	signer := must(smx509.ParseCertificate(read("s.cer")))
	recipient := must(smx509.ParseCertificate(read("t.cer")))
	data := read(os.Args[2])
	ciphers := map[string]pkcs.Cipher{"cbc": pkcs.SM4CBC, "gcm": pkcs.SM4GCM}
	if os.Args[1] == "generate" {
		key := must(smx509.ParsePKCS8PrivateKey(read("s.der")))
		first := must(smx509.ParseCertificate(read("first.cer")))
		second := must(smx509.ParseCertificate(read("second.cer")))
		multi := must(pkcs7.NewSMSignedData(data))
		config := pkcs7.SignerInfoConfig{ExtraUnsignedAttributes: []pkcs7.Attribute{{
			Type: asn1.ObjectIdentifier{1, 2, 156, 10197, 6, 1, 4, 2, 100}, Value: []byte{1, 2},
		}}}
		check(multi.AddSigner(first, key, config))
		check(multi.AddSigner(second, must(smx509.ParsePKCS8PrivateKey(read("t.der"))), pkcs7.SignerInfoConfig{}))
		multi.AddCertificate(must(smx509.ParseCertificate(read("issuer.cer"))))
		write("multi", must(multi.Finish()))
		for _, name := range []string{"signed", "direct", "detached"} {
			signed := must(pkcs7.NewSMSignedData(data))
			if name == "direct" {
				check(signed.SignWithoutAttr(signer, key, pkcs7.SignerInfoConfig{}))
			} else {
				check(signed.AddSigner(signer, key, pkcs7.SignerInfoConfig{}))
			}
			if name == "detached" {
				signed.Detach()
			}
			write(name, must(signed.Finish()))
		}
		for name, cipher := range ciphers {
			write(name, must(pkcs7.EncryptSM(cipher, data, []*smx509.Certificate{recipient})))
			combined := must(pkcs7.NewSMSignedAndEnvelopedData(data, cipher))
			check(combined.AddSigner(signer, key))
			check(combined.AddRecipient(recipient))
			write("combined-"+name, must(combined.Finish()))
		}
		return
	}
	key := must(smx509.ParsePKCS8PrivateKey(read("t.der")))
	compare := func(got []byte) {
		if !bytes.Equal(got, data) {
			panic("GM content mismatch")
		}
	}
	parse := func(name string) *pkcs7.PKCS7 { return must(pkcs7.Parse(read("swift-" + name + ".der"))) }
	for _, name := range []string{"signed", "detached"} {
		signed := parse(name)
		if name == "detached" {
			signed.Content = data
		}
		check(signed.Verify())
		compare(signed.Content)
	}
	for name := range ciphers {
		compare(must(parse(name).Decrypt(recipient, key)))
		combined := parse("combined-" + name)
		compare(must(combined.DecryptAndVerify(recipient, key, combined.Verify)))
	}
	roots := smx509.NewCertPool()
	roots.AddCert(must(smx509.ParseCertificate(read("root.cer"))))
	for _, name := range []string{"multi", "multi-combined"} {
		signed := parse(name)
		if len(signed.CRLs) != 2 || len(signed.Signers) != 2 ||
			len(signed.Signers[0].UnauthenticatedAttributes)+len(signed.Signers[1].UnauthenticatedAttributes) != 1 {
			panic("unexpected signer, CRL or unsigned attribute count")
		}
		verify := func() error { return signed.VerifyWithChain(roots) }
		if name == "multi" {
			check(verify())
			compare(signed.Content)
		} else {
			compare(must(signed.DecryptAndVerify(recipient, key, verify)))
		}
	}
	println("Verified both Swift SM2 signatures, chains, CRL and attribute counts with gmsm")
	println("Verified Swift SignedData, SignedAndEnvelopedData and SM4-CBC/GCM with gmsm")
}
