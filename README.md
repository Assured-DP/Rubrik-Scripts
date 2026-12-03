# Rubrik-Scripts
Assured DP Public Rubrik Scripts

Assured Data Protection is a Rubrik as a Service and Disaster Recovery as a Service provider. As part of our management and delivery of services we end up building customer scripting on behalf of our customers. This GitHub repository is provided without warranty or guarantee, but as a collection of tools to be incorporated as needed for those administering Rubrik systems.

This README acts as a file and function list of the scripts in the repository.

MSSQL/ | SQL Server backup, export and copy-down with Rubrik
------ | -----
Filename(s): | MSSQL/AssuredRubrikSql.psm1, MSSQL/Start-AssuredCopyDown.ps1, MSSQL/copydown.config.example.json, MSSQL/Test-AssuredRubrikSql.ps1
Summary: | PowerShell module with function-specific commands for on-demand SQL backups, exports that never overwrite (optionally left in RESTORING state), availability group seeding, live mounts, and excluding copy-down databases from SLA Domains. Includes a nightly copy-down job.
Requires: | Windows PowerShell 5.1 or PowerShell 7, the SqlServer module, and an RSC service account
Notes: | Works through either the Rubrik cluster API or RSC with the same commands. See [MSSQL/README.md](MSSQL/README.md) for setup.

orannfstab.py | Create oranfstab and mtab
------ | -----
Filename: | create_oranfstab.py
Summary: | Generates the oranfstab and mtab files for oracle systems that are leveraging oranfs and RMAN writing to managed volumes
Requires: | requests, urllib3, time
Notes: | Allows for comma-separated list or oracle node source IPs. Each rubrik node is considered an NFS server and the floating IP is the path. Script will consolidate managed volume exports to a single rubrik node entry in the script.


Export-SQLDatabase.ps1 | Export all databases in a file
------- | -------
Filename: | Export-SQLDatabase.ps1
Summary: | Exports all of the SQL Databases listed in the SQLJobsFile.json file and uses the targets and files instructed in that file
Requires: | Powershell 5.0 or newer and Rubrik CDM SDK
Notes: | Assumes that the full path for the JSON file is available and that an API token is being leveraged.


LM-SQLDatabase.ps1 | Export all databases in a file
------- | -------
Filename: | LM-SQLDatabase.ps1
Summary: | livemounts all of the SQL Databases listed in the SQLJobsFile.json file and uses the target specfied. Does not require the file names in the file.
Requires: | Powershell 5.0 or newer and Rubrik CDM SDK
Notes: | Assumes that the full path for the JSON file is available and that an API token is being leveraged.

filerecovery.py | Single File Recovery Tool
------- | -------
Filename: | filerecovery.py
Summary: | Recovers a file or a folder from a vmware virtual machine and restores it to a target folder after download. This is useful when recovering from a different source VM than the target and also when traversing a windows system can cause unintended consequences (UTF Changes, as an example).
Requires: | requests
Notes: | Assumes that the target path is mounted locally to the system running the script. Will not connect to remote UNC or NFS paths on demand.


setup_users.py | Setup identical users across many Rubrik clusters
------- | -------
Filename(s): | setup_users.py, targetlist.json, users.json
Summary: | Allows the user to enter a list of users via the keyboard or load a JSON list of users (users.json example). Once the users are loaded, the script then pulls a list of available target clusters by leveraging targetlist.json with clusters and b64encoded passwords for the admin account. Currently the script is hardcoded to use admin account and hardcoded to require the b64encoded password lives in the targetlist.
Requires: | requests
Notes: | requires the targetlist.json is in the same folder and preconfigured. Allows operator to enter the location of the users.json path as an absolute link. Script has been tested in Python 2.7. would need modifications for 3.x


getnetworks... | Gets all VMs with their network adapters and MAC addresses from a Nutanix cluster
------- | -------
Filename(s): | getnetworks.py (Linux Python 2.7), getnetworks.win.py (Windows python 3.6), getnetworks.win27.py (windows Python 2.7)
Summary: | Creates a JSON file that has all the VMs in a nutanix cluster, along with their associated NIC, MAC, and Network name
Requires: | requests
Notes: | Assumes Prism is on the default ports, would need modification for different ports.


archivereport.py | Polls all objects assigned to an SLA and returns the most recent snap date and most recent archive snap date
------- | -------
Filename(s): | archivereport.py (2.7 python)
Summary: | Creates a CSV file formatted as date-time-clustername.csv containing clustername, object name, SLA name, latest snap, and latest archived snap
Requires: | requests, pytz, json, sys, datetime, syslog, threading
Notes: | Variable maxSessions can be configured for how many nodes you want to run this against. The scripts will thread the jobs by object type within an SLA. For example, an SLA with VMs and MSSQL will have two threads, one for VMs and one for SQL. You can set maxThreads to limit the number of python threads or expand them. Rubrik has a limitation of 10 sessions so any setting above 10 for maxSessions will have a performance penalty as the script will reauthenticate any dropped sessions due to excessive sessions.


OnDemandBackup.ps1 | Runs a single OnDemand backup for a hard-coded object against a specific SLA
------- | -------
Filename(s): | OnDemandBackup.ps1 (Powershell 5.1, Rubrik-Module)
Summary: | Creates an OnDemand Backup for a single object. 
Requires: | Powershell 5.1, Rubrik-Module
Notes: | Need to create a creds file, instructions in the code body. All variables are hard-coded instead of passed as parameters as the intent is each script would be for a specific object. Code is pre-configured to support 4 different object types (vmware/vm, mssql, filesets, and hyperv/vm). Code describes where to set the variables and requires host informatioin for filset or SQL backups.


gethypervnetworks.ps1 | Pulls All network information for VMs for SCVMM or Hyper-V Hosts connected to a Rubrik
------- | -------
Filename(s): | gethypervnetworks.ps1 (Powershell 5.1, Rubrik-Module)
Summary: | Pulls all network information from a Rubrik for Hyper-V and SCVMM hosts
Requires: | Powershell 5.1, Rubrik-Module
Notes: | Code needs to have the Rubrik target updated as the rubrikhost variable. Script will prompt for those credentials. The Active windows user will be used to connect to Hyper V and or SCVMM and will require rights. If SCVMM then it is required to have the console installed locally to get the powershell modules, otherwise the script will fail.


relicmanagement.py | Tool for managing replicated and local relics
------- | -------
Filename(s): | relicmanagement.py
Summary: | Tool for managing replicated and local relics more efficiently than the UI
Requires: | python3.6, requests, urllib3, time
Notes: | Code connects to the target Rubrik and will inventory all known connected replication clusters and unmanaged snapshots. Script will import all unmanaged snaps in 50 object increments. Once completed, the user can select which source clusters to deep index for unmanaged snaps. Indexing runs in the background. Once complete you can drill down though each cluster and the objects in that cluster to select snaps. The tool allows to specify which snaps for which objects and then perform a mass delete or SLA reassign across them.


Export-Files.ps1 | Exports Source to Destination from one Filset to another
------- | -------
Filename(s): | Export-Files.ps1
Summary: | Exports File or a Folder from a fileset to another host of the same type
Requires: | powershell 7.x and Rurik SDK for Powershell
Notes: | The required parameters are listed in the beginning of the file. Any parameter not specified will pull the default parameter


archive_tier_data_export.py | 
------- | -------
Filename(s): | archive_tier_data_export.py
Summary: | Scrapes the event logs for all archive activites and records the upload and tiering sizes for all objects.
Requires: | python3.6, requests, urllib
Notes: | This process is single threaded and can take an exceptionally long time on a large cluster. There is error handling for objects with no snapshots or events that are continously running.


simplegetLiveMounts.py | 
------- | -------
Filename(s): | simplegetLiveMounts.py
Summary: | Pulls all livemounts and then lists which nodes are attached to live mounts. Useful for determining which nodes are unsafe to reboot during a recovery.
Requires: | python3.6, requests, urllib, rubrikSDK.py
Notes: | This is single threaded, pulls each type, and then compares against node IPs to determine linkage. Some objects are not able to be linked, such as AHV and HyperV

