DESCRIPTION = "Web server application showcasing video streaming over Ethernet \
using the Polarfire SoC Video kit's Video4Linux pipeline"

SECTION = "examples"
LICENSE = "MIT & GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302 \
                    file://${WORKDIR}/tsn/uart/regaccess_tsn.c;beginline=1;endline=1;md5=fcab174c20ea2e2bc0be64b493708266"
PR = "r0"

RDEPENDS:${PN} += "bash python3-core python3-ctypes"
INSANE_SKIP:${PN} += "already-stripped"
UART_PATH="/srv/www/tsn/uart"
SYSTEM_CONF="/etc"

SRC_URI:append = "file://. "

B = "${WORKDIR}/build"

do_compile() {
	${CC} ${CPPFLAGS} ${CFLAGS} -shared -fPIC \
		-Wl,-soname,libregaccess.so.1 ${LDFLAGS} \
		-o ${B}/libregaccess.so.1.0 ${WORKDIR}/tsn/uart/regaccess_tsn.c
}

do_install:append () {
	install -d ${D}${UART_PATH}
	install -m 0755 ${WORKDIR}/tsn/uart/* ${D}${UART_PATH}

	chown -R 1:root ${D}${UART_PATH}/

	install -d ${D}${libdir}
	install -m 0755 ${B}/libregaccess.so.1.0 ${D}${libdir}/
	ln -s libregaccess.so.1.0 ${D}${libdir}/libregaccess.so.1
}

FILES:${PN} += "${UART_PATH}/* ${libdir}/libregaccess.so.1*"

COMPATIBLE_MACHINE = "mpfs-motor-control-kit-tsn"
