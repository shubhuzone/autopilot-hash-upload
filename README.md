# Autopilot Hash Upload

Register a Windows PC in Windows Autopilot from the first setup screen (OOBE), wait for its deployment profile, and restart straight into enrollment. No CSV export or import.

**Version 2** installs nothing on the PC for the default sign-in. It calls Microsoft Graph directly, so there is no NuGet prompt, no PowerShell Gallery download and no module conflict.

## Do you need this script?

Use the first option that fits.

| Situation | Best route |
|---|---|
| New PCs bought from an OEM, or from a reseller in the Microsoft CSP program | Ask the seller to [register them for you](https://learn.microsoft.com/autopilot/registration-overview). Nobody touches the PC. |
| Windows 11, Microsoft Entra join only, and no pre-provisioning or self-deploying mode | [Windows Autopilot device preparation](https://learn.microsoft.com/autopilot/device-preparation/compare). It needs no hardware hash. |
| Everything else: Windows 10, hybrid join, pre-provisioning, self-deploying, existing stock, lab PCs | This script. |

## One-time setup per tenant

1. **Automatic enrollment:** Intune > Devices > Enrollment > Windows > Automatic Enrollment. Set the MDM user scope to All, or to a group that contains your users.
2. **Device group:** create a dynamic device group for each group tag. For the tag `HR`:

   ```
   (device.devicePhysicalIds -any (_ -eq "[OrderID]:HR"))
   ```

3. **Deployment profile:** create a Windows Autopilot deployment profile and assign it to that group.
4. **Enrollment Status Page:** assign one to the same group, and block only on the apps users need on day one.
5. **Consent:** the first run in a tenant may ask an administrator to approve *Microsoft Graph Command Line Tools* for the two permissions listed under Security.

The technician needs the **Intune Administrator** role, or a custom Intune role with the *Enrollment programs* permissions. If you use PIM, activate the role before you start.

## Use it

Connect the PC to the internet first. On the Wi-Fi page of setup, connect and stop there.

### From a USB stick (easiest for more than one PC)

Copy `run-cloud.bat` and `Upload-AutopilotHash-Interactive.ps1` to the stick. On the PC, press `Shift+F10` (on some laptops `Fn+Shift+F10`) and run:

```
D:\run-cloud.bat
```

The drive letter may differ.

### From GitHub

Press `Shift+F10` and type:

```
cd /d %TEMP%
curl -fLo r.bat https://raw.githubusercontent.com/shubhuzone/autopilot-hash-upload/main/run-cloud.bat && r.bat
```

### What happens next

1. Choose how to sign in. Enter picks **Code**: open the address shown on your phone or another PC, and type the code.
2. Check the tenant name and confirm it.
3. Type a group tag. Tags already in use are listed, and you are warned about a new one.
4. Wait for `RESULT: OK`. In OOBE the PC restarts by itself into the Autopilot sign-in page.

### Options

Add these after `run-cloud.bat` or `r.bat`:

| Option | Effect |
|---|---|
| `-TenantId contoso.com` | Only allows sign-in to this tenant, and skips the tenant question |
| `-GroupTag HR` | Skips the group tag question |
| `-SignIn Code`, `Window` or `Csv` | Skips the sign-in menu |
| `-NoRestart` | Never restarts the PC |

## Results

| Result | Meaning | What to do |
|---|---|---|
| OK | Registered, and a profile is assigned | Nothing. If setup looks unchanged after the restart, [reset the PC](https://learn.microsoft.com/autopilot/add-devices). |
| REGISTERED, BUT NO PROFILE YET | No group or profile matched in 30 minutes | Fix the group rule or the profile assignment, wait for *Assigned* in Intune, then restart the PC. Do not continue setup before that. |
| CSV SAVED | Nothing was uploaded | Import the file in Intune > Devices > Enrollment > Windows Autopilot > Devices. Do not open it in Excel first. |
| FAILED, 808 | The PC belongs to another tenant | The previous owner must remove it, or Microsoft Support can with proof of purchase. |
| FAILED, access denied | The role is missing or not active | Activate the role, then run again. |

A PC that is already registered in your tenant is not an error. The script keeps the registration and updates the group tag if you type a new one.

The log is `C:\ProgramData\AutopilotUpload\upload.log`. It contains the serial number and tenant name, but no passwords or tokens.

## Security

- **Permissions requested:** `DeviceManagementServiceConfig.ReadWrite.All` and `User.Read`. Nothing else.
- **No stored credentials:** there is no app secret, and the access token exists only in memory.
- **Code sign-in:** Microsoft [recommends blocking device code flow](https://learn.microsoft.com/entra/identity/conditional-access/policy-block-authentication-flows) where possible. If your tenant blocks it, leave the block in place and choose **Window**. That option downloads Microsoft's `Microsoft.Graph.Authentication` module, checks the signatures, and removes the module afterwards.
- **Only enter a code that you started yourself.**
- **You run this as an administrator, so control the source.** For production use, fork the repository into your organisation, change `SOURCE` in `run-cloud.bat` to your copy, and require review for changes. A USB copy that you have checked also works.

## Status

Version 2 passes a 38-scenario simulation against a mock Microsoft Graph service, but has not yet been confirmed on a real PC and tenant. Try it on one PC before using it more widely. Issues and feedback are welcome.

## License

MIT. See [LICENSE](LICENSE).
