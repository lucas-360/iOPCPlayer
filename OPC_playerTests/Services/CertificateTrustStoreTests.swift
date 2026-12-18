//
//  CertificateTrustStoreTests.swift
//  OPC_playerTests
//
//  Server-certificate trust (validity, time override, changed certificate,
//  CA chain, import) and the own client certificate (status, no silent
//  renewal, explicit renew/import with archive, PEM/DER). Runs against a
//  temporary pki folder, never the app's.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import Security
@testable import OPC_player

/// Test certificates (generated for these tests only; keys protect nothing).
enum CertificateFixtures {
    static let expiredPEM = """
-----BEGIN CERTIFICATE-----
MIIDHTCCAgWgAwIBAgIUJPJP0dzIrDjPTalCfK4z1Jm7aTgwDQYJKoZIhvcNAQEL
BQAwFjEUMBIGA1UEAwwLRXhwaXJlZCBQTEMwHhcNMjAwMTAxMDAwMDAwWhcNMjEw
MTAxMDAwMDAwWjAWMRQwEgYDVQQDDAtFeHBpcmVkIFBMQzCCASIwDQYJKoZIhvcN
AQEBBQADggEPADCCAQoCggEBAKJag7PqrKN95U1si55v66ywDum0Jn+28dnubF4v
+Pv6p8tsLShkwxWtQ8nQ46RqT3XRPbdHbhL466h+SLREpxBSI29DKRCoZP+rYjDX
fA6l6oDLJ6qTeNZfJdFQkP1QN/FTfOGCoQit0y7XSwNjMk/DDHK5QPRbc6Lu+nUS
B+aqNghUnMWdlV8f8TlU6nu9O+ULLrI5T/BeCO7Nm1O08y976dpsitCQe6g1RLGx
5Ex/8ntUT3DJXljOI/GgQ5zRH9N5N3K5/Fz+WciRWgG4HHrXJEFiREFmR55ftgmS
/qOyZaYcvjFisKosU+IkIEV9IsSDlOGt1N/1RPYKIwZpgY0CAwEAAaNjMGEwDAYD
VR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCBPAwHQYDVR0lBBYwFAYIKwYBBQUHAwEG
CCsGAQUFBwMCMCIGA1UdEQQbMBmGDHVybjp0ZXN0OnBsY4IJcGxjLmxvY2FsMA0G
CSqGSIb3DQEBCwUAA4IBAQB9DBphzase47y5UlLxLCQka2pMDvcjZ+n826miKHog
whY+GtmNsgi8rpvWWCeqXLqEkuLXjABYsXcOQv692a6eScwCwO4Q41NmRthFq+p7
tmJRRpH0mBPP/B8Kzh0b0urNnRZBXicm3UaD/TODjh2XlAd3Uvm2YuiBS9Crl1Ht
J9MitXLevNnROrKFv8W2ZxSznaWLQNcvjnUhOahyJNNwaE4lYMeRBFcURtVjpDav
YTt+NpgrQYs8RnsZ9kHHSGVr8IkD/2PhRKQV2DbVTDGCVNOsWRzsyIuuqTeZP++x
zp0WNhqj6iraAQDJnhQ4cobRMjQKEg/FTgAyW46WxSgc
-----END CERTIFICATE-----
"""

    static let futurePEM = """
-----BEGIN CERTIFICATE-----
MIIDGzCCAgOgAwIBAgIUXfJ/Gj1nfMKJ9a6zYUivz3h63GwwDQYJKoZIhvcNAQEL
BQAwFTETMBEGA1UEAwwKRnV0dXJlIFBMQzAeFw00MDAxMDEwMDAwMDBaFw00MTAx
MDEwMDAwMDBaMBUxEzARBgNVBAMMCkZ1dHVyZSBQTEMwggEiMA0GCSqGSIb3DQEB
AQUAA4IBDwAwggEKAoIBAQCU+W3XL1TxvK/LSVqGFD3NjOiqIzI/zqfuSzhwBbBr
THW1aslXDDeu4ijVjshfOoRrtr+uw5rbrRLnhKoEbDbJsaSXD2jcfACc2bAHn26C
1E5hC1oyvcJSLT0Va6xJxNJSv8faw2ezQIPVLdWy/Xairy/J3HmVM1QJVZ6F8X9p
5vRsg/dBuy1c1mvLPr7vGnvEv16sGCHONYdKUKjXXVrvAgprnFUw6l+QVBGTWMCA
saUENOxfojI64Ttbs2SvCtJivCps5QZJkwUi2VfeiMwRturFRjQCl2h1ud6vM+6J
nn407kDtszmQDQEp4IYVxq6yjDugevDStGaXlmk24A2rAgMBAAGjYzBhMAwGA1Ud
EwEB/wQCMAAwDgYDVR0PAQH/BAQDAgTwMB0GA1UdJQQWMBQGCCsGAQUFBwMBBggr
BgEFBQcDAjAiBgNVHREEGzAZhgx1cm46dGVzdDpwbGOCCXBsYy5sb2NhbDANBgkq
hkiG9w0BAQsFAAOCAQEAT5dp6toJyAEVfl+sNy/Sq6OOXdpsSMwK4hKTmvu0Uz8v
/GAGGsnLDcO0n7ijO71lKfMio0zRBJI/go5hzGOTfwClnXjZTFRolnQuDzG3zfeE
1AO8B2BSjSh/FH8IUIfBEMIwXfb7OT8dLuYU9WWoQ65nEwpQybeV/AwyzFoJdclT
vRgVZbNiapJjD+qIkcEAbtwkEbTyg8tTeCxZ5it4fESidFaI/6B1uZsp2pWPQmaG
pfWxP5GDIXH8FxgWtCtzEUwITCnG7CdEqQ/DGLD2j4j3/gmTuJvCTLGYf/U8QUyP
JVwZfFYTfF7Z7SuIgwrdK1orx/MPcAvtNykl0d5l/A==
-----END CERTIFICATE-----
"""

    static let caPEM = """
-----BEGIN CERTIFICATE-----
MIIDHjCCAgagAwIBAgIUM4p5aHR1hMUk80vDYZeB3jWDx34wDQYJKoZIhvcNAQEL
BQAwJzEWMBQGA1UEAwwNVGVzdCBQbGFudCBDQTENMAsGA1UECgwEVGVzdDAeFw0y
NjEwMTIxNTE5MTdaFw0zNjEwMDkxNTE5MTdaMCcxFjAUBgNVBAMMDVRlc3QgUGxh
bnQgQ0ExDTALBgNVBAoMBFRlc3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEK
AoIBAQCH7lyCgWn3YKltU+H5sZrZ0Vz29MZ1c3t0DtNuNr0WmqyFn+q553I4YuD2
Zl5gJHuCFBijic1kQYkq/bfPEOgh/iCLLOnZgpgcPdG9xxZWsl1uhiv8QpmjAhIY
SGcjSJKRVw5vkfkMPquNwMK0u1kAx5OJ+/4Bn2F4xl5Crp2D49jTpC8Qv0JVuJvD
PqbIEAWZUZhHYuVsWMyOR1gPxnOKl/r+B8f+L+8PIfWGmG9lNsVpB8rqeorH1hAc
tduvjQCi7IX7E/60BWpdcd1Q1ap/Ic9zyEqTRQJXuIBmncrgPPllpJrygzc3a4P6
IUuq8OEwPnNQcKYFKVzfsB2D3is1AgMBAAGjQjBAMA8GA1UdEwEB/wQFMAMBAf8w
DgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBQ8OcQcRKkK4Ko6RcO1sKkrUemDYDAN
BgkqhkiG9w0BAQsFAAOCAQEAbZldpO8ZfpXwpDztJxjjfvUPD0TRCICwA31FQv0w
ZWjuBqlG+4InauEBRpPfEig/VWe1F4S9ywiuyaz3k55umpYRX3epzIuh8Q68osWC
VW6TLnw2eIzm8A1E1yVQJNnSqcE2pmGbzZjyP8Y+e23gjrZmZCDx8A9/UEWFbmcJ
maJD2NUvkVx6jl5OKz8BTom4WTIsmoSHxqrQhsqxgjXtKIHXCj2WygyWB2BGQfBZ
3fJTGbp0dKYAHMyQSco+8O+vLaWR4TnR1alvPv7aMIskZl1gQu/IF8d7WyKPRnWS
VKPA1jDbIc3TZTxY1VIOrThKBuxN5vbfNS/+cm8wc/UqRw==
-----END CERTIFICATE-----
"""

    static let leafPEM = """
-----BEGIN CERTIFICATE-----
MIIDOjCCAiKgAwIBAgIUJ2hb9OxVt+ZrjHEu1tt5hoFlgwYwDQYJKoZIhvcNAQEL
BQAwJzEWMBQGA1UEAwwNVGVzdCBQbGFudCBDQTENMAsGA1UECgwEVGVzdDAeFw0y
NjEwMTIxNTE5MThaFw0zNjEwMDkxNTE5MThaMCIxETAPBgNVBAMMCFBMQyBMZWFm
MQ0wCwYDVQQKDARUZXN0MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA
j04cvfj27SsmuRliiRlYGIlBRrLx47swoojqObqzAY+xHKKL3B/VCBhvYs54LN4Q
bO8AQnTZTu9cVEWdk1g1YfImqhZGC2RFh5Xmmmd/vR0sUg1myCbvkaLKy5xO4C6L
Db7PCj4HICACStzW3XGv/kPFa1cz1qEA6kUzoYLRUa3pnf2KeDa/0+mQKRXPGBja
Y4zYQzAJ4L81rqIdI25KT87GidnaOEHeQUzbH0xl6Lk39KnUGEu3afZ8PL70VEaS
MDL0sFREV1I2LMUvTOBdlqkLGlML6jut4CfehYBD60U44ejUJ9fc8Y+R8tgfd2bJ
uZFA4krdO0VujCLCUoTDXQIDAQABo2MwYTAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB
/wQEAwIE8DAdBgNVHSUEFjAUBggrBgEFBQcDAQYIKwYBBQUHAwIwIgYDVR0RBBsw
GYYMdXJuOnRlc3Q6cGxjgglwbGMubG9jYWwwDQYJKoZIhvcNAQELBQADggEBAAsM
CBZazSKA6c6g74Gbs4DUIpcpQBeoPJOMs3Qa/S4UKHYZ1Dg5CX/cNqwEh6o/C102
e0eLnMoJsgAjHqJgAWGskZlRCM6W9IPmHDqgk745WIP95EOPA/VjkYw5DHWvbUdG
mCvvPfmioHHq07x1wrCSS79pAvua/7GTQXQKjFHJy0Qjm+ae5oR25SkjpSWD7fA5
sCmpWxS+NI9PMN4GDodGxycKxPGQmYS4FJSRMWlsR1F55Ire2hWiUcy4Yny0rSyH
S7e3F25Cd/jYLxdubOAV0nJb+kWMhKioIiTYrJozEWwNIC4DRaumgZ9O8IURfVYv
ifqYKHpsD9asUfQaDPI=
-----END CERTIFICATE-----
"""

    static let clientPEM = """
-----BEGIN CERTIFICATE-----
MIIDJDCCAgygAwIBAgITMXFHoTnoVa5InmkPRyyZAEba+jANBgkqhkiG9w0BAQsF
ADAaMRgwFgYDVQQDDA9JbXBvcnRlZCBDbGllbnQwHhcNMjYxMDEyMTUxOTE4WhcN
MzYxMDA5MTUxOTE4WjAaMRgwFgYDVQQDDA9JbXBvcnRlZCBDbGllbnQwggEiMA0G
CSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDVofS5g/fPk7CjW7fJ/j5qgpWww/xS
ypbgcyNmqS96QB+r33V6UWh6ZYTsdCtCetcrm3OkV48Oonglwd5WT8qfGM+X9DDa
Y0QasH5Xuu67CTxh/ebi+QGodrbDDVhhXrLBBjdOHWrRYgXbk0MO+DMvF+KoRti9
o5F5bXPdtTJc8oBG2yNlyLGkU1E6U7nFTUpLLJGJ8ftwHnUhg3hbvT0Zbyu45cKn
/eQPCVo78z6U34AOvrWmIzDDu+5hV6MxJ6FZfL6W2uqUPup7ZdiXYIx1+2LbTd31
MhpHWUH8ws6zz+SxVmGZjKP5e0J1MCQYQTO8pKGAu5+x52xMm51zICphAgMBAAGj
YzBhMAwGA1UdEwEB/wQCMAAwDgYDVR0PAQH/BAQDAgTwMB0GA1UdJQQWMBQGCCsG
AQUFBwMBBggrBgEFBQcDAjAiBgNVHREEGzAZhgx1cm46dGVzdDpwbGOCCXBsYy5s
b2NhbDANBgkqhkiG9w0BAQsFAAOCAQEAZvyq+geFNPT/lbsb3R9+u3XHc2KZ75yM
i3SUh1ptOQeSqmuC/Io28fmgOJ2gIlqtRC2knGik21SYk29hyrkqY3pEXN7GIAqU
dktgnDNK2uViYB/hs7OUwooSRFFgNehZ9NyvgTlB7XwBET4hNgC1Y9aNxpYLTfBP
xIOArwebizk/7psIOX0bv2JUZbSUfa6Pegv9cVViF4o2XZLavfOaAaEsaC3hRAkD
u1jIoHpzKPRfWT9pkFE9JsjOx0BZqiMSf+53I4evww10C+B/OqQZ+lfpu2L3rMQY
Fbj63c6PqdK6VW19d68wEq8y6sOc7s5kFUWQGKmEG9OmA+NIVyXGFw==
-----END CERTIFICATE-----
"""

    /// Generated test key for the fixtures above; it protects nothing.
    static let clientKeyPKCS8 = """
-----BEGIN PRIVATE KEY-----
MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQDVofS5g/fPk7Cj
W7fJ/j5qgpWww/xSypbgcyNmqS96QB+r33V6UWh6ZYTsdCtCetcrm3OkV48Oongl
wd5WT8qfGM+X9DDaY0QasH5Xuu67CTxh/ebi+QGodrbDDVhhXrLBBjdOHWrRYgXb
k0MO+DMvF+KoRti9o5F5bXPdtTJc8oBG2yNlyLGkU1E6U7nFTUpLLJGJ8ftwHnUh
g3hbvT0Zbyu45cKn/eQPCVo78z6U34AOvrWmIzDDu+5hV6MxJ6FZfL6W2uqUPup7
ZdiXYIx1+2LbTd31MhpHWUH8ws6zz+SxVmGZjKP5e0J1MCQYQTO8pKGAu5+x52xM
m51zICphAgMBAAECggEATEi6xIv1L3BDgPG9XSmmTA45OZeiQEYLPjafC4eaZoMD
TDJNFtJ/BkW+A1kwIVsP/ohR8Ps7IDSvxnvF0vhHGCyZ5F7UGwebSBSB6P3dRXh0
0WEC00Wra+aIOHpJduuD1R1NHl2uyPnBsbiSF4RVcpmK3CAAQSdpSPzmhOKxCzL9
jozMYoQ4Hp2npqXbON20AkaPH+Sp6hPy6PgBAZxcXG2rdLZbIjKPDFo0LQ2hcB1Z
U/rhx1Hl1LRbvnV0GLC6sRunFR6q6NP/LHdZf9G0RNBKgzid65FXKSFV9mROQaOL
krVzGvr5oj5tHwtBshJQdTpYrN90UpW0h8IN5rITKQKBgQD2qopg+11tQqhU+Ee7
v/gtbRBRVLjr+c3rzIkvsI75oj+q5hQs007bd86aAYRBhzplqTGqLL9kFozoyHjs
rtqpNaGDoBtb62VDC//EtacwjONhTjxBYOMZCLehng4RWIYjBx69See6pMV5gyDW
BA817NkCRwI86ojdG7d+X+NhrwKBgQDdt2tEEzRuxdoWOXQ5BOgayhXY08GxjTkM
z7/pkTIuGoINTQ5HILyVpzV+iQuGCYXusNq3TjSNIoQO/va1IQq0xyzmjFsif3fV
2zAw/TvoKvEdDsCEfTaJaT7EfolILRU8I0gYsyshEFxwsY7TlrND+yC69DyZj+Kg
ok196P2I7wKBgQDihcEoyQ6GXVWrGor9z5DBXsxCdHSSOMkzx5Ugl5rlg2vGrR5Q
AAoGIGM6KTRk3SPy4ks6xXdKGi9zQ09RxE4IYLkf4LPfWTCYPve2lT+hpXDXFnrd
a3WCsu+4Wyb+JPaiSlKfcLR/Qfwb2CEaiYXSdtzfa4iRmqzvqRl80+BD/wKBgQCM
yIDWExPCGuOmJQlFg3YWPKeurJdbNH87QVds6gNg/vgBliIwy/qzVB9Fn6OvkrB2
pdnbd08rJvWPyBnDXZ28uJQsOIdN2n6vTqTFFqdJfqrndoyMFC3jBu8SOf7V07qe
GxEWjf4e2pK4BCba9+AQlI9t5tPr9k9DDIwEHUOQBQKBgCrNLlg4tMGWmNPXZHXV
FJyY8xxCB5b5/bzgnE6Zf6UT4DGRr5hVPMtZ8r0doGTemioa+7YtPfBytHqO8QRm
75RS+fbktXLfb6a/RDUCN5BpM+Vt3FA5l0WIfULRwtGyWHP/CoaJ3jX6iSOgFoJE
weEN3FSwrPaXUKuBtzIUjrkK
-----END PRIVATE KEY-----
"""

    /// Generated test key for the fixtures above; it protects nothing.
    static let clientKeyPKCS1 = """
-----BEGIN RSA PRIVATE KEY-----
MIIEpAIBAAKCAQEA1aH0uYP3z5Owo1u3yf4+aoKVsMP8UsqW4HMjZqkvekAfq991
elFoemWE7HQrQnrXK5tzpFePDqJ4JcHeVk/KnxjPl/Qw2mNEGrB+V7ruuwk8Yf3m
4vkBqHa2ww1YYV6ywQY3Th1q0WIF25NDDvgzLxfiqEbYvaOReW1z3bUyXPKARtsj
ZcixpFNROlO5xU1KSyyRifH7cB51IYN4W709GW8ruOXCp/3kDwlaO/M+lN+ADr61
piMww7vuYVejMSehWXy+ltrqlD7qe2XYl2CMdfti203d9TIaR1lB/MLOs8/ksVZh
mYyj+XtCdTAkGEEzvKShgLufsedsTJudcyAqYQIDAQABAoIBAExIusSL9S9wQ4Dx
vV0ppkwOOTmXokBGCz42nwuHmmaDA0wyTRbSfwZFvgNZMCFbD/6IUfD7OyA0r8Z7
xdL4RxgsmeRe1BsHm0gUgej93UV4dNFhAtNFq2vmiDh6SXbrg9UdTR5drsj5wbG4
kheEVXKZitwgAEEnaUj85oTisQsy/Y6MzGKEOB6dp6al2zjdtAJGjx/kqeoT8uj4
AQGcXFxtq3S2WyIyjwxaNC0NoXAdWVP64cdR5dS0W751dBiwurEbpxUequjT/yx3
WX/RtETQSoM4neuRVykhVfZkTkGji5K1cxr6+aI+bR8LQbISUHU6WKzfdFKVtIfC
DeayEykCgYEA9qqKYPtdbUKoVPhHu7/4LW0QUVS46/nN68yJL7CO+aI/quYULNNO
23fOmgGEQYc6Zakxqiy/ZBaM6Mh47K7aqTWhg6AbW+tlQwv/xLWnMIzjYU48QWDj
GQi3oZ4OEViGIwcevUnnuqTFeYMg1gQPNezZAkcCPOqI3Ru3fl/jYa8CgYEA3bdr
RBM0bsXaFjl0OQToGsoV2NPBsY05DM+/6ZEyLhqCDU0ORyC8lac1fokLhgmF7rDa
t040jSKEDv72tSEKtMcs5oxbIn931dswMP076CrxHQ7AhH02iWk+xH6JSC0VPCNI
GLMrIRBccLGO05azQ/sguvQ8mY/ioKJNfej9iO8CgYEA4oXBKMkOhl1VqxqK/c+Q
wV7MQnR0kjjJM8eVIJea5YNrxq0eUAAKBiBjOik0ZN0j8uJLOsV3Shovc0NPUcRO
CGC5H+Cz31kwmD73tpU/oaVw1xZ63Wt1grLvuFsm/iT2okpSn3C0f0H8G9ghGomF
0nbc32uIkZqs76kZfNPgQ/8CgYEAjMiA1hMTwhrjpiUJRYN2FjynrqyXWzR/O0FX
bOoDYP74AZYiMMv6s1QfRZ+jr5KwdqXZ23dPKyb1j8gZw12dvLiULDiHTdp+r06k
xRanSX6q53aMjBQt4wbvEjn+1dO6nhsRFo3+HtqSuAQm2vfgEJSPbebT6/ZPQwyM
BB1DkAUCgYAqzS5YOLTBlpjT12R11RScmPMcQgeW+f284JxOmX+lE+Axka+YVTzL
WfK9HaBk3poqGvu2LT3wcrR6jvEEZu+UUvn25LVy32+mv0Q1AjeQaTPlbdxQOZdF
iH1C0cLRslhz/wqGid41+okjoBaCRMHhDdxUsKz2l1CrgbcyFI65Cg==
-----END RSA PRIVATE KEY-----
"""

    /// Generated test key for the fixtures above; it protects nothing.
    static let leafKeyPKCS8 = """
-----BEGIN PRIVATE KEY-----
MIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYwggSiAgEAAoIBAQCPThy9+PbtKya5
GWKJGVgYiUFGsvHjuzCiiOo5urMBj7EcoovcH9UIGG9izngs3hBs7wBCdNlO71xU
RZ2TWDVh8iaqFkYLZEWHleaaZ3+9HSxSDWbIJu+RosrLnE7gLosNvs8KPgcgIAJK
3Nbdca/+Q8VrVzPWoQDqRTOhgtFRremd/Yp4Nr/T6ZApFc8YGNpjjNhDMAngvzWu
oh0jbkpPzsaJ2do4Qd5BTNsfTGXouTf0qdQYS7dp9nw8vvRURpIwMvSwVERXUjYs
xS9M4F2WqQsaUwvqO63gJ96FgEPrRTjh6NQn19zxj5Hy2B93Zsm5kUDiSt07RW6M
IsJShMNdAgMBAAECggEAHKn6aEpV88sDkBcihTtHSoMbxi0xYoSU/hHGTf1I5GlO
OyTNNl68oQWoM/qKAal6XhuxMNnIBLiufmG9WtVUOi7yKmfRo2IvYScr7NsCazyc
Wp45HpRhK3+FMlRl14QfxsRRi+Ir0TJt2vUQ2lLs6b47DRUwdoAWW4Wzhd0RitVi
qcjljGq1+JFm/hKBrk5WCRcReWVmeQUPPCeq8AmnARuYcrSOIJGtW4ilcL1BH+KC
+W/tfeq1hrcPa7amYvRuQaOP6vtyoGPL87SuuLhGi8eXzm4uu7spHZxrwLy7rekc
W6bMY0aChYTfCRSH/Y9GArsDedd64q2XzV5eNvkEcQKBgQDB+P+pVS28PExurdkM
liAIagI18aqdngvWYGnW8fiAdTAvRaX/UBlqd+ujUzz5ENyff36zIYbwxOJ2NJHJ
t6rUZzvPEdDQsGAYrZw4eselnqKff53hQDfNQ87IRzrk8Jo+3wzwQaZIY45+X/Pr
slZdcuk8uDavmXsTkKuiw3ZzcQKBgQC9IV2QkugUpnQQrB+I4Gdga5kpjprzg8F9
2rkB1UChQMw/mto3NT4Yv5S+3csqFy+/ZP7bqKTi5RonKs4DvgLk2y9Aovk9Cuk5
DpAzTwDzm/GDTp+GgCqss8+xlUcOmGIAYJrFLIE2qLPN4/5p33jNw69cKONvOMOk
iK4/OSTArQKBgDNZ/iUQHcmFlR5/+8QvQk+38NnjHq4Xlz6ry5lR+d3YKGd7YtTS
mcfr84ALm0q8wgufryUxLQ40sVdl12q1qw4MPnM1XjjBWM9vtrnlF1GrS5Y6LMvj
OmKnHuk6okbVw5/9YOmCF8l2QdUHBgZR8jdPIpwmkKOwWDr3w9iVMpihAoGAI9kd
KPgPcUqTmU1mtMUEEyyR3WSgTiPdGwPIKWbIV0g27p9lWS2IVZyKjxrvFU1LyZVV
EUGH71HJgT8FyYPMfKBm9nNtlnpo9l2iS3dgEMywHFlct1u3uwBiD6Dh1QxhFv04
mML0wu17Fz1tzZeECExdArTlVwGFY7xcerNUGgkCgYArwEmQJvkKrEQxPxhzF7TS
EArQTZ4rZFBcTXwiBrMZmOtA/lLH/W8U0k9qx6/SSGXVF3gyuuUD5ZsLOu1ZJPRD
zdeso+tN3R/SCFgxqH0b5GioSJ0hCudwbRD3mznz4WJ2RO1kkaHUrzYI8FcQpBCV
b0y0iqkN+I7HBIpEh49y7Q==
-----END PRIVATE KEY-----
"""

    /// Self-signed, SAN: URI urn:test:ipplc, DNS plc-ip.local, IP 10.0.0.9.
    static let ipPEM = """
-----BEGIN CERTIFICATE-----
MIIDDjCCAfagAwIBAgIULeZ3xMuWl6fPDKltsWww5OzRz24wDQYJKoZIhvcNAQEL
BQAwETEPMA0GA1UEAwwGUExDIElQMB4XDTI2MTAxMjE3NTYzNFoXDTM2MTAwOTE3
NTYzNFowETEPMA0GA1UEAwwGUExDIElQMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A
MIIBCgKCAQEAqxzPf4jJ579NlAjL639RakMKbfX0gWvPmXA0YK7z04bcfb98Dmdt
1caKn8Dc+Lg52dwZ77w/ML/mJBeD2w2Lh3vn1E0tOQUgcCzqHrV2l8I7E0TJWb7G
hPxaQEzeNNp1daz8IWuSlYUJqwzQhBOh+GTWalm/chR83CL4ijBUd1JoOBiiBrbx
5BldETpM6wCedIiN7JsZsi+rEW1fVhk2YtQUJGXktqtWO2COFsMSGk0PROSmc7Dr
wuIyS9B9w8rS//MNm9tV24U9exvS74bDl3cZ3q9WlgaRS4ziClx+hLSwoJPNFBOA
ojmwPENyD4USC27XOB32tut2hBimFDBrIQIDAQABo14wXDAdBgNVHQ4EFgQUwNTp
0lyk5RKvwwOdJa77XUojPDwwLQYDVR0RBCYwJIYOdXJuOnRlc3Q6aXBwbGOCDHBs
Yy1pcC5sb2NhbIcECgAACTAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4IB
AQA2w5WwmtpecZYI476IosTXjphUKe5tgQ/CkIME2R7Wy1gky3GtdjbHyHhu+8Wa
L9FmGvKhjTag6fWw0fcCP8rf5BVpf2OS2o14L3MRWU/7EK/r7nhQqdHL4Ci2wqDC
emSRZ8bQH69dOo6za1H5IxJ+UsChYYDVtA2fMynSiE3SDyMbzycsgBtLlDdbpPJR
YHmDEtYl+SXD9cKiCaT1i9KSLlaEoxIdNwCikGe2MMy+bDmrO9Xt1La6IkkWvsv9
gU83LvBKgtl8fcWu+vYM1P+oKIvGL2/6/s5Fiv1cW4/75HsTi+A2msBKZs9x3cKN
MP+FSRkZtqX5lZoe+ZDrbjLy
-----END CERTIFICATE-----
"""

    /// CRL issued by `ipPEM`'s key.
    static let crlPEM = """
-----BEGIN X509 CRL-----
MIIBaTBTAgEBMA0GCSqGSIb3DQEBCwUAMBExDzANBgNVBAMMBlBMQyBJUBcNMjYx
MDEyMTgwNTA5WhcNMzYxMDA5MTgwNTA5WqAOMAwwCgYDVR0UBAMCAQEwDQYJKoZI
hvcNAQELBQADggEBAE+79BDSrEdNT5Hhhirj0O+ZXEk9bwIq8wsrp0G4t7ARgu1+
MmcYJ3Z/ohetnSXdORFp5j5VqkbXbJNb9SEm5URbB+7YQbxaCmFsAaOcLKCJLlC8
YYgut/T/isnfT9uAOJJztURhZDZVUsro/zP+13Biq+HDClYMvarVic4EZzLsenhM
5P6OFhzurtw5yGCUhCherd4tYLzr05/CU7vo7I3VI9ylXEj7WneSMkHMy7Kl7MwT
b5FPnnk46RpiLJkAryLibUDrUOgTogMX1NTpWRar4Vy0Xui5DPR3e/6Ha7AYCA4K
lrs9Hqz0cSYb6QkBMaDnUkiChWCTK7WJL4Q/Qx4=
-----END X509 CRL-----
"""

    static func der(_ pem: String) -> Data {
        CertificateTrustStore.certificateDER(from: Data(pem.utf8)) ?? Data()
    }
}

final class CertificateTrustStoreTests: XCTestCase {

    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-PKI-\(UUID().uuidString)", directoryHint: .isDirectory)
        CertificateTrustStore.useDirectoryForTesting(folder)
    }

    override func tearDown() {
        CertificateTrustStore.useDirectoryForTesting(TestPaths.pki)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func write(_ text: String, _ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }

    // Validity

    func test_timeValidity_expiredFutureAndValid() throws {
        let expired = CertificateFixtures.der(CertificateFixtures.expiredPEM)
        let future = CertificateFixtures.der(CertificateFixtures.futurePEM)
        XCTAssertFalse(expired.isEmpty)
        guard case .expired = CertificateTrustStore.timeValidity(of: expired) else { return XCTFail("expected expired") }
        guard case .notYetValid = CertificateTrustStore.timeValidity(of: future) else { return XCTFail("expected not yet valid") }
        let inside = try XCTUnwrap(HistoryTimestamp.date(from: "2020-06-01T00:00:00Z"))
        XCTAssertEqual(CertificateTrustStore.timeValidity(of: expired, now: inside), .valid)
    }

    func test_pin_refusesInvalidDates_andAnOverrideIsNoTrust() {
        let expired = CertificateFixtures.der(CertificateFixtures.expiredPEM)
        guard case .timeInvalid(.expired) = CertificateTrustStore.pin(expired) else { return XCTFail("must refuse") }
        XCTAssertFalse(CertificateTrustStore.isTrusted(expired))
        XCTAssertFalse(CertificateTrustStore.trust(expired), "Legacy API reports the refusal")

        XCTAssertEqual(CertificateTrustStore.pin(expired, ignoringTimeValidity: true), .trusted)
        XCTAssertFalse(CertificateTrustStore.isTrusted(expired), "A time override is no trust; the C++ verifier rejects it")
        XCTAssertEqual(CertificateTrustStore.timeOverrideThumbprints(), [CertificateTrustStore.thumbprint(expired)])
        XCTAssertTrue(CertificateTrustStore.info(for: expired).ignoresTimeValidity)

        XCTAssertTrue(CertificateTrustStore.untrust(expired))
        XCTAssertTrue(CertificateTrustStore.timeOverrideThumbprints().isEmpty, "Untrust removes the override too")
        XCTAssertFalse(CertificateTrustStore.isTrusted(expired))
    }

    // Details

    func test_info_readsSubjectAltNameIssuerAndFingerprints() {
        let leaf = CertificateTrustStore.info(for: CertificateFixtures.der(CertificateFixtures.leafPEM))
        XCTAssertEqual(leaf.commonName, "PLC Leaf")
        XCTAssertEqual(leaf.applicationUri, "urn:test:plc")
        XCTAssertEqual(leaf.dnsNames, ["plc.local"])
        XCTAssertTrue(leaf.issuer.contains("Test Plant CA"), leaf.issuer)
        XCTAssertFalse(leaf.isSelfSigned)
        XCTAssertFalse(leaf.isCertificateAuthority)
        XCTAssertEqual(leaf.keySizeBits, 2048)
        XCTAssertEqual(leaf.sha1Thumbprint.count, 40)
        XCTAssertEqual(leaf.thumbprint, "15e86687450c08f18a4dce7a4ce9b608678e5f127464c908f2dc82f8c6a80c27")

        let ca = CertificateTrustStore.info(for: CertificateFixtures.der(CertificateFixtures.caPEM))
        XCTAssertTrue(ca.isCertificateAuthority)
        XCTAssertTrue(ca.isSelfSigned)
    }

    func test_fingerprintLines_breakOnlyBetweenWholeBytes() {
        let leaf = CertificateTrustStore.info(for: CertificateFixtures.der(CertificateFixtures.leafPEM))
        let sha256 = leaf.thumbprintLines.split(separator: "\n")
        XCTAssertEqual(sha256.count, 2)
        XCTAssertEqual(sha256.map { $0.split(separator: ":").count }, [16, 16])
        XCTAssertEqual(sha256.joined(separator: ":"), leaf.thumbprintGrouped, "Only line breaks are added")
        XCTAssertEqual(leaf.sha1Lines.split(separator: "\n").map { $0.split(separator: ":").count }, [10, 10],
                       "Balanced lines instead of 16 and 4")
        XCTAssertEqual(CertificateDisplayInfo.fingerprintLines("AB:CD:EF"), "AB:CD:EF")
        XCTAssertEqual(CertificateDisplayInfo.fingerprintLines("AB:CD:EF", maxBytesPerLine: 2), "AB:CD\nEF")
        XCTAssertEqual(CertificateDisplayInfo.fingerprintLines("", maxBytesPerLine: 4), "")
    }

    func test_pem_roundTripAndLineLength() {
        let der = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let pem = CertificateTrustStore.pemEncoded(der)
        XCTAssertTrue(pem.hasPrefix("-----BEGIN CERTIFICATE-----\n"))
        XCTAssertTrue(pem.split(separator: "\n").allSatisfy { $0.count <= 64 })
        XCTAssertEqual(CertificateTrustStore.certificateDER(from: Data(pem.utf8)), der)
        XCTAssertEqual(CertificateTrustStore.certificateDER(from: der), der)
        XCTAssertNil(CertificateTrustStore.certificateDER(from: Data("nope".utf8)))
    }

    // Changed certificate and CA trust

    func test_changedCertificateOfKnownServerIsRecognized() {
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let other = CertificateFixtures.der(CertificateFixtures.clientPEM)
        XCTAssertEqual(CertificateTrustStore.pin(leaf, forServer: "opc.tcp://PLC.local:4840"), .trusted)
        let previous = CertificateTrustStore.previouslyTrustedCertificate(forServer: "opc.tcp://plc.local:4840/path", presented: other)
        XCTAssertEqual(previous?.thumbprint, CertificateTrustStore.thumbprint(leaf))
        XCTAssertNil(CertificateTrustStore.previouslyTrustedCertificate(forServer: "opc.tcp://plc.local:4840", presented: leaf))
        // A certificate recorded for another port is that server's own, not
        // a previous one of this server: first contact, no change warning.
        XCTAssertNil(CertificateTrustStore.previouslyTrustedCertificate(forServer: "opc.tcp://plc.local:4841", presented: other))
    }

    func test_pinWithoutServerRecord_countsForAnotherPortOfTheHost() {
        // Pinned before servers were recorded: same ApplicationUri under
        // another port of a host the certificate names is the same server.
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let other = CertificateFixtures.der(CertificateFixtures.clientPEM)
        XCTAssertEqual(CertificateTrustStore.pin(leaf), .trusted)
        let otherPort = CertificateTrustStore.previouslyTrustedCertificate(forServer: "opc.tcp://plc.local:4841", presented: other)
        XCTAssertEqual(otherPort?.thumbprint, CertificateTrustStore.thumbprint(leaf))
    }

    func test_removesReplacedCertificate_onlyWhenRecordedForThisServerAlone() {
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let other = CertificateFixtures.der(CertificateFixtures.clientPEM)

        // Pinned before servers were recorded: found by its ApplicationUri,
        // it may serve another port of the device, so it stays.
        XCTAssertEqual(CertificateTrustStore.pin(leaf), .trusted)
        XCTAssertFalse(CertificateTrustStore.removesReplacedCertificate(leaf, forServer: "opc.tcp://plc.local:4840"))

        // Recorded for this server only: replacing removes it.
        CertificateTrustStore.rememberServer("opc.tcp://plc.local:4840", for: leaf)
        XCTAssertTrue(CertificateTrustStore.removesReplacedCertificate(leaf, forServer: "opc.tcp://PLC.local:4840/path"))
        XCTAssertFalse(CertificateTrustStore.removesReplacedCertificate(other, forServer: "opc.tcp://plc.local:4840"),
                       "Not the certificate recorded for this server")

        // Another port records it as well: it stays.
        CertificateTrustStore.rememberServer("opc.tcp://plc.local:4841", for: leaf)
        XCTAssertFalse(CertificateTrustStore.removesReplacedCertificate(leaf, forServer: "opc.tcp://plc.local:4840"))
    }

    func test_isRecordedForOtherServer_ignoresTheOwnEntryAndThePath() {
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let other = CertificateFixtures.der(CertificateFixtures.clientPEM)
        XCTAssertEqual(CertificateTrustStore.pin(leaf, forServer: "opc.tcp://plc.local:4840"), .trusted)
        XCTAssertFalse(CertificateTrustStore.isRecordedForOtherServer(leaf, except: "opc.tcp://PLC.local:4840/path"))
        XCTAssertTrue(CertificateTrustStore.isRecordedForOtherServer(leaf, except: "opc.tcp://plc.local:4841"))

        // The second port shares the certificate; renewing the first one
        // must keep it for the second.
        CertificateTrustStore.rememberServer("opc.tcp://plc.local:4841", for: leaf)
        XCTAssertEqual(CertificateTrustStore.pin(other, forServer: "opc.tcp://plc.local:4840"), .trusted)
        XCTAssertTrue(CertificateTrustStore.isRecordedForOtherServer(leaf, except: "opc.tcp://plc.local:4840"))
        XCTAssertFalse(CertificateTrustStore.isRecordedForOtherServer(other, except: "opc.tcp://plc.local:4840"))
    }

    func test_sharedApplicationUriOnAnotherHost_isNoChangedCertificate() {
        // Many devices announce the same default ApplicationUri; a second such
        // server is a first contact, not an attack.
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let other = CertificateFixtures.der(CertificateFixtures.clientPEM)
        XCTAssertEqual(CertificateTrustStore.info(for: other).applicationUri, CertificateTrustStore.info(for: leaf).applicationUri)
        XCTAssertEqual(CertificateTrustStore.pin(leaf, forServer: "opc.tcp://plc.local:4840"), .trusted)
        XCTAssertNil(CertificateTrustStore.previouslyTrustedCertificate(forServer: "opc.tcp://10.0.0.9:4840", presented: other))
        XCTAssertNil(CertificateTrustStore.previouslyTrustedCertificate(forServer: "opc.tcp://second-plc:4840", presented: other))
    }

    func test_ipAddressSubjectAltName_namesTheHost() {
        let info = CertificateTrustStore.info(for: CertificateFixtures.der(CertificateFixtures.ipPEM))
        XCTAssertEqual(info.dnsNames, ["plc-ip.local"])
        XCTAssertEqual(info.ipAddresses, ["10.0.0.9"])
        XCTAssertTrue(info.names(host: "10.0.0.9"))
        XCTAssertTrue(info.names(host: "PLC-IP.local"))
        XCTAssertFalse(info.names(host: "10.0.0.10"))
        XCTAssertEqual(CertificateTrustStore.normalizedHost("[::FFFF:10.0.0.9]"), CertificateTrustStore.normalizedHost("::ffff:10.0.0.9"))
        XCTAssertEqual(CertificateTrustStore.ipString(Data([192, 168, 0, 1])), "192.168.0.1")
        XCTAssertNil(CertificateTrustStore.ipString(Data([1, 2, 3])))
    }

    // Revocation lists

    func test_revocationList_importDeduplicatesAndRemoves() throws {
        let url = try write(CertificateFixtures.crlPEM, "plant.crl")
        let stored = try CertificateTrustStore.importRevocationList(from: url)
        XCTAssertEqual(try CertificateTrustStore.importRevocationList(from: url), stored)
        // The temporary folder is reached through a symlink (/var and
        // /private/var): compare resolved paths.
        func resolved(_ paths: [String]) -> [String] {
            paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        }
        XCTAssertEqual(resolved(CertificateTrustStore.revocationListPaths()), resolved([stored.path]))
        let der = try XCTUnwrap(CertificateTrustStore.revocationListDER(from: Data(CertificateFixtures.crlPEM.utf8)))
        XCTAssertEqual(CertificateTrustStore.revocationListDER(from: der), der, "DER input is accepted as is")

        XCTAssertFalse(CertificateTrustStore.removeRevocationList(at: url.path), "Only files of the store")
        let listed = try XCTUnwrap(CertificateTrustStore.revocationListPaths().first)
        XCTAssertTrue(CertificateTrustStore.removeRevocationList(at: listed), "A path from the listing is accepted")
        XCTAssertTrue(CertificateTrustStore.revocationListPaths().isEmpty)
        XCTAssertFalse(CertificateTrustStore.removeRevocationList(at: stored.path), "Already removed")
    }

    func test_revocationList_rejectsCertificatesAndJunk() throws {
        for (text, name) in [(CertificateFixtures.leafPEM, "cert.crl"), ("hello", "junk.crl")] {
            let url = try write(text, name)
            XCTAssertThrowsError(try CertificateTrustStore.importRevocationList(from: url)) { error in
                XCTAssertEqual(error as? CertificateStoreError, .notARevocationList)
            }
        }
        XCTAssertTrue(CertificateTrustStore.revocationListPaths().isEmpty)
    }

    /// Trust evaluation may block: off the main thread, like in the app.
    @concurrent func test_importedAuthorityTrustsTheCertificatesItIssued() async throws {
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        XCTAssertFalse(CertificateTrustStore.isTrusted(leaf))
        let caURL = try write(CertificateFixtures.caPEM, "ca.pem")
        let imported = try CertificateTrustStore.importTrustedCertificate(from: caURL)
        XCTAssertTrue(imported.isCertificateAuthority)
        XCTAssertTrue(CertificateTrustStore.isTrusted(leaf))
        XCTAssertFalse(CertificateTrustStore.isTrusted(CertificateFixtures.der(CertificateFixtures.clientPEM)))
        XCTAssertEqual(CertificateTrustStore.trustedCertPaths().count, 1, "The CA goes into open62541's trust list")
    }

    /// Trust evaluation may block: off the main thread, like in the app.
    @concurrent func test_missingAuthorityHint_onlyForCertificatesOfAnUntrustedCA() async throws {
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let hint = try XCTUnwrap(ConnectionTrust.missingAuthorityHint(for: leaf),
                                 "Pinning a CA-issued leaf alone is not enough")
        XCTAssertTrue(hint.contains("Test Plant CA"), hint)
        XCTAssertNil(ConnectionTrust.missingAuthorityHint(for: CertificateFixtures.der(CertificateFixtures.caPEM)),
                     "A self-signed certificate needs no authority")

        _ = try CertificateTrustStore.importTrustedCertificate(from: try write(CertificateFixtures.caPEM, "ca.pem"))
        XCTAssertNil(ConnectionTrust.missingAuthorityHint(for: leaf), "The authority is trusted now")
    }

    func test_importTrusted_rejectsExpiredAndJunk() throws {
        let expiredURL = try write(CertificateFixtures.expiredPEM, "expired.pem")
        XCTAssertThrowsError(try CertificateTrustStore.importTrustedCertificate(from: expiredURL)) { error in
            guard case .timeInvalid = error as? CertificateStoreError else { return XCTFail("\(error)") }
        }
        let junkURL = try write("hello", "junk.cer")
        XCTAssertThrowsError(try CertificateTrustStore.importTrustedCertificate(from: junkURL)) { error in
            XCTAssertEqual(error as? CertificateStoreError, .notACertificate)
        }
    }

    // Own client certificate

    func test_clientImport_validatesKeyAndArchivesPreviousPair() throws {
        let certURL = try write(CertificateFixtures.clientPEM, "client.pem")
        let wrongKey = try write(CertificateFixtures.leafKeyPKCS8, "leaf.key")
        XCTAssertThrowsError(try CertificateTrustStore.importClientCertificate(certificate: certURL, privateKey: wrongKey)) { error in
            XCTAssertEqual(error as? CertificateStoreError, .keyDoesNotMatch)
        }
        let encrypted = try write("-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIB\n-----END ENCRYPTED PRIVATE KEY-----\n", "enc.key")
        XCTAssertThrowsError(try CertificateTrustStore.importClientCertificate(certificate: certURL, privateKey: encrypted)) { error in
            XCTAssertEqual(error as? CertificateStoreError, .encryptedKey)
        }

        let pkcs8 = try write(CertificateFixtures.clientKeyPKCS8, "client.key")
        let imported = try CertificateTrustStore.importClientCertificate(certificate: certURL, privateKey: pkcs8)
        XCTAssertEqual(imported.commonName, "Imported Client")
        guard case .valid = CertificateTrustStore.clientCertificateStatus() else { return XCTFail("expected valid") }
        XCTAssertEqual(CertificateTrustStore.ownCertificateInfo()?.thumbprint, imported.thumbprint)
        let pem = try XCTUnwrap(CertificateTrustStore.exportOwnCertificate(format: .pem))
        XCTAssertTrue(String(decoding: pem, as: UTF8.self).contains("BEGIN CERTIFICATE"))
        XCTAssertFalse(String(decoding: pem, as: UTF8.self).contains("PRIVATE KEY"), "The key is never exported")
        let attributes = try FileManager.default.attributesOfItem(atPath: CertificateTrustStore.ownKeyPath)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let pkcs1 = try write(CertificateFixtures.clientKeyPKCS1, "client1.key")
        _ = try CertificateTrustStore.importClientCertificate(certificate: certURL, privateKey: pkcs1)
        let archive = CertificateTrustStore.ownDir.appending(path: "archive")
        let archived = try FileManager.default.contentsOfDirectory(atPath: archive.path(percentEncoded: false))
        XCTAssertEqual(archived.count, 1, "The replaced pair is archived, not deleted")
    }

    func test_clientCertificate_isNotRenewedSilentlyBeforeExpiry() throws {
        let certURL = try write(CertificateFixtures.clientPEM, "client.pem")
        let keyURL = try write(CertificateFixtures.clientKeyPKCS8, "client.key")
        let imported = try CertificateTrustStore.importClientCertificate(certificate: certURL, privateKey: keyURL)
        let notAfter = try XCTUnwrap(imported.notAfter)

        // Ten days before the end: warning state, certificate kept.
        let soon = notAfter.addingTimeInterval(-10 * 86_400)
        XCTAssertEqual(CertificateTrustStore.clientCertificateStatus(now: soon), .expiringSoon(notAfter: notAfter))
        XCTAssertEqual(CertificateTrustStore.provisionClientCertificate(now: soon), .existing(.expiringSoon(notAfter: notAfter)))
        XCTAssertEqual(CertificateTrustStore.ownCertificateInfo()?.thumbprint, imported.thumbprint)

        XCTAssertEqual(CertificateTrustStore.clientCertificateStatus(now: notAfter.addingTimeInterval(60)), .expired(notAfter: notAfter))
        XCTAssertEqual(CertificateTrustStore.clientCertificateStatus(now: notAfter.addingTimeInterval(-400 * 86_400)), .valid(notAfter: notAfter))
    }

    func test_explicitRenewal_createsNewPairAndArchivesOld() throws {
        let created = CertificateTrustStore.provisionClientCertificate()
        guard case .created(let first) = created else { return XCTFail("expected a new pair, got \(created)") }
        let renewed = CertificateTrustStore.renewClientCertificate()
        guard case .renewed(let old, let new) = renewed else { return XCTFail("expected renewal, got \(renewed)") }
        XCTAssertEqual(old, first)
        XCTAssertNotEqual(old, new)
        let info = try XCTUnwrap(CertificateTrustStore.ownCertificateInfo())
        XCTAssertEqual(info.applicationUri, CertificateTrustStore.clientApplicationUri)
        let archive = CertificateTrustStore.ownDir.appending(path: "archive")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path(percentEncoded: false)).count, 1)
    }

    func test_ownFolder_isOwnerOnly_alsoWhenCreatedEarlier() throws {
        // A folder an older version created with the default mode.
        try FileManager.default.createDirectory(at: CertificateTrustStore.ownDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: NSNumber(value: 0o755)])
        _ = CertificateTrustStore.provisionClientCertificate()
        let attributes = try FileManager.default.attributesOfItem(atPath: CertificateTrustStore.ownDir.path(percentEncoded: false))
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }
}
