// FreeBSD 15.2 kern identity exports. Keep LP64 sizes consistent with
// sys/conf/newvers.sh. No code or mutable data in this table.
.balign 4
.global osreldate, ostype, osrelease, version
osreldate:
    .long 1502000
ostype:
    .asciz "FreeBSD"
osrelease:
    .asciz "15.2-RELEASE"
    .zero 32 - (. - osrelease)
version:
    .asciz "FreeBSD 15.2-RELEASE (SwiftBSD)"
    .zero 256 - (. - version)
    .size osreldate, ostype - osreldate
    .size ostype, osrelease - ostype
    .size osrelease, version - osrelease
    .size version, . - version
