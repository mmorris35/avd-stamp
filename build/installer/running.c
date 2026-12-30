/*
 * The installer's one custom action (data/folder.json installer.check): is a Stamp running on this PC?
 * Type 1 (a DLL in the Binary table), immediate, not elevated; the C runtime is linked in (/MT). It is compiled by
 * build/Installer.ps1 where the MSI is made; the DLL is never in the repository.
 *
 * mark.h is written by the build from data/folder.json: STAMP_MARK (running.prefix and upgrade_code), STAMP_ERROR (the
 * row of the MSI's Error table with the refusal's words) and STAMP_FILES (installer.check.files). None of them is a
 * property of the MSI: a property can be set on the command line.
 *
 * Only "it does not exist" means that no Stamp runs. Every other answer, access denied too, means that one runs: the
 * action shows the Error row (a window for a person, a line in the log for a silent install) and fails, and msiexec
 * ends with 1603. A custom action can't return a code of its own:
 * https://learn.microsoft.com/windows/win32/msi/custom-action-return-values
 * OpenMutexW and ERROR_FILE_NOT_FOUND: https://learn.microsoft.com/windows/win32/api/synchapi/nf-synchapi-openmutexw
 *
 * No Stamp runs: when nobody has set REINSTALLMODE, it becomes STAMP_FILES ("a": write every file, whatever its
 * version number). Without it Windows Installer leaves out a file whose own version number is lower than the installed
 * one's, and then deletes that one with the old product. A row in the Property table would be ICE40's warning:
 * https://learn.microsoft.com/windows/win32/msi/ice40 and https://learn.microsoft.com/windows/win32/msi/reinstallmode
 * A repair (msiexec /f) sets REINSTALLMODE itself, and it stays as it was set.
 */
#include <windows.h>
#include <msi.h>
#include <msiquery.h>
#include "mark.h"

UINT __stdcall StampRunningCheck(MSIHANDLE install)
{
    HANDLE mark = OpenMutexW(SYNCHRONIZE, FALSE, STAMP_MARK);
    DWORD why = GetLastError();
    MSIHANDLE record;

    if (mark == NULL && why == ERROR_FILE_NOT_FOUND) {
        WCHAR mode[2] = L"";
        DWORD length = 2;
        if (MsiGetPropertyW(install, L"REINSTALLMODE", mode, &length) == ERROR_SUCCESS && length == 0) {
            MsiSetPropertyW(install, L"REINSTALLMODE", STAMP_FILES);
        }
        return ERROR_SUCCESS;
    }
    if (mark != NULL) {
        CloseHandle(mark);
    }
    record = MsiCreateRecord(1);
    if (record != 0) {
        MsiRecordSetInteger(record, 1, STAMP_ERROR);
        MsiProcessMessage(install, INSTALLMESSAGE_ERROR, record);
        MsiCloseHandle(record);
    }
    return ERROR_INSTALL_FAILURE;
}
