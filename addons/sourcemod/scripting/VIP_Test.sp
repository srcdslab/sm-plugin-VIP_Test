//------------------------------------------------------------------------------
// GPL LISENCE (short)
//------------------------------------------------------------------------------
/*
 * Copyright (c) 2014 R1KO

 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.

 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.

 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 
 * ChangeLog:
		1.0.0 -	Релиз
		1.0.1 -	Исправлена кодировка
				Совместимость с версией ядра 1.1.2 R
				Добавлен лог получения тестового VIP-статуса.
				Добавлен финский перевод.
		1.0.2 -	Исправлена ошибка когда невозможно взять VIP-статус повторно.
		1.0.3 -	При попытке взять VIP-статус повторно будет показано сколько времени осталось.
				Добавлена поддержка MySQL.
				Изменено сообщение в лог.
		1.0.4 - Update syntax to SM 1.11
		1.0.5 - Check if SteamID is valid to give VIP Test.
				Translations from CRLF to LF.
				French translate
		1.0.6 - Prevent attempt to give VIP Test to a player who already has VIP status.
				Fix FI translation.
		1.0.7 - Upgrade to utf8mb4
		1.0.8 - No need to lock/unlock database - All queries are asynchronous.
		1.0.9 - Simplify connect db logic - Use async connect.
		1.0.10 - Use SourceMod 1.12 methodmaps.
		1.0.11 - SQL auto reconnect: retry on connect failure and on lost connection.
		1.0.15 - SQLite: when a lookup fails with "database disk image is malformed",
				rebuild the table without the damaged row.
*/
#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <vip_core>

#define DB_CHARSET "utf8mb4"
#define DB_COLLATION "utf8mb4_unicode_ci"

public Plugin myinfo =
{
	name = "[VIP] Test",
	author = "Loneypro",
	description = "Players can test vip features for a set of time",
	version = "1.0.15",
	url = ""
};

Database g_hDatabase;
Handle g_hReconnectTimer;
bool g_bDBMySQL;
bool g_bConnecting;
bool g_bRepairing;
bool g_bRepairDisabled;
float g_fReconnectInterval;
int g_iTestTime;
int g_iTestInterval;
char g_sTestGroup[64];

public void OnPluginStart()
{
	ConVar hCvar = CreateConVar("sm_vip_test_group", "Test VIP", "Группа для тестового VIP-статуса / Test VIP group");
	hCvar.AddChangeHook(OnTestGroupChange);
	hCvar.GetString(g_sTestGroup, sizeof(g_sTestGroup));
	
	ConVar hCvar1 = CreateConVar("sm_vip_test_time", "120", "На сколько времени выдавать тестовый VIP-статус (значение зависит от sm_vip_time_mode) / VIP-Test duration (value depends on sm_vip_time_mode)", 0, true, 0.0);
	hCvar1.AddChangeHook(OnTestTimeChange);
	g_iTestTime = hCvar1.IntValue;
	
	ConVar hCvar2 = CreateConVar("sm_vip_test_interval", "3600", "Через сколько времени можно повторно брать тестовый VIP-статус (значение зависит от sm_vip_time_mode) (0 - Запретить брать повторно) / How often player can request test VIP status (value depends on sm_vip_time_mode) (0 - deny new requests)");
	hCvar2.AddChangeHook(OnTestIntervalChange);
	g_iTestInterval = hCvar2.IntValue;

	ConVar hCvar3 = CreateConVar("sm_vip_test_reconnect_interval", "30.0", "Через сколько секунд повторять попытку подключения к базе данных / Delay in seconds between database reconnection attempts", 0, true, 5.0);
	hCvar3.AddChangeHook(OnReconnectIntervalChange);
	g_fReconnectInterval = hCvar3.FloatValue;

	AutoExecConfig(true, "vip_test", "vip");
	
	RegConsoleCmd("sm_testvip", TestVIP_CMD);
	RegConsoleCmd("sm_viptest", TestVIP_CMD);

	RegAdminCmd("sm_clear_viptest", ClearTestVIP_CMD, ADMFLAG_ROOT);

	Connect_DB();

	LoadTranslations("vip_test.phrases");
	LoadTranslations("vip_core.phrases");
}

public void OnTestTimeChange(ConVar hCvar, const char[] oldVal, const char[] newVal)
{
	g_iTestTime = hCvar.IntValue;
}
public void OnTestIntervalChange(ConVar hCvar, const char[] oldVal, const char[] newVal)
{
	g_iTestInterval = hCvar.IntValue;
}
public void OnReconnectIntervalChange(ConVar hCvar, const char[] oldVal, const char[] newVal)
{
	g_fReconnectInterval = hCvar.FloatValue;
}
public void OnTestGroupChange(ConVar hCvar, const char[] oldVal, const char[] newVal)
{
	strcopy(g_sTestGroup, sizeof(g_sTestGroup), newVal);
}

stock void Connect_DB()
{
	if (g_bConnecting || g_hDatabase != null)
	{
		return;
	}

	g_bConnecting = true;

	// Database.Connect() implicitly falls back to a local SQLite database
	// named "vip_test" when no matching entry exists in databases.cfg, so
	// this single async call covers both the MySQL and SQLite cases.
	Database.Connect(DB_OnConnect, "vip_test");
}

stock void ScheduleReconnect()
{
	if (g_hReconnectTimer == null)
	{
		g_hReconnectTimer = CreateTimer(g_fReconnectInterval, Timer_Reconnect);
	}
}

public Action Timer_Reconnect(Handle hTimer)
{
	g_hReconnectTimer = null;
	Connect_DB();
	return Plugin_Stop;
}

// Returns true if the error means the connection to the database was lost.
stock bool IsConnectionLostError(const char[] sError)
{
	return (StrContains(sError, "gone away", false) != -1
		|| StrContains(sError, "Lost connection", false) != -1
		|| StrContains(sError, "Can't connect", false) != -1
		|| StrContains(sError, "Broken pipe", false) != -1);
}

// Logs a query error and triggers a reconnect if the connection was lost.
stock void HandleQueryError(const char[] sCallback, const char[] sError)
{
	LogError("%s: %s", sCallback, sError);

	if (g_hDatabase != null && IsConnectionLostError(sError))
	{
		LogError("Lost connection to the database, reconnecting...");
		delete g_hDatabase;
		Connect_DB();
	}
}

// SQLite only: a damaged record makes every read of that row fail with this
// error, while the rest of the table and the primary key index stay readable
// (Z.ESCAPE, 2026-11-29: 4 bytes of one row header overwritten, NiDE-gg/ze-configs-private#855).
stock bool IsCorruptionError(const char[] sError)
{
	return (StrContains(sError, "malformed", false) != -1);
}

// Rebuilds the SQLite table without the row of this client when reading it fails.
// The player loses their trial record and can take a trial again.
stock void RepairClientRow(int iClient)
{
	if (g_bDBMySQL || g_hDatabase == null || g_bRepairing || g_bRepairDisabled)
	{
		return;
	}

	char sQuery[256], sAuth[32];
	if (!GetClientAuthId(iClient, AuthId_Steam2, sAuth, sizeof(sAuth)))
	{
		return;
	}

	g_bRepairing = true;

	// Answered from the primary key index alone (covering index): it gives the
	// rowid of the damaged row without reading the row itself.
	FormatEx(sQuery, sizeof(sQuery), "SELECT rowid FROM `vip_test` WHERE `auth` = '%s' LIMIT 1;", sAuth);

	DataPack hPack = new DataPack();
	hPack.WriteString(sAuth);
	g_hDatabase.Query(SQL_Callback_RepairFindRow, sQuery, hPack);
}

public void SQL_Callback_RepairFindRow(Database hOwner, DBResultSet hQuery, const char[] sError, DataPack hPack)
{
	if (hQuery == null || !hQuery.FetchRow())
	{
		// The index itself is damaged (or the row is gone): leave the file
		// alone, it needs a manual rebuild while the server is stopped.
		LogError("SQLite repair: cannot locate the damaged row of table vip_test%s%s. Repair the database file manually.", sError[0] ? ": " : "", sError);
		g_bRepairing = false;
		g_bRepairDisabled = true;
		delete hPack;
		return;
	}

	if (g_hDatabase == null)
	{
		g_bRepairing = false;
		delete hPack;
		return;
	}

	int iRowId = hQuery.FetchInt(0);
	hPack.WriteCell(iRowId);

	char sQuery[256];
	Transaction hTxn = new Transaction();
	hTxn.AddQuery("DROP TABLE IF EXISTS `vip_test_repair`;");
	hTxn.AddQuery("CREATE TABLE `vip_test_repair` (\
					`auth` VARCHAR(24) NOT NULL PRIMARY KEY, \
					`end` INTEGER UNSIGNED NOT NULL);");

	// Two rowid ranges: the table b-tree is searched by rowid, so the cell of
	// the damaged row is never decoded.
	FormatEx(sQuery, sizeof(sQuery), "INSERT INTO `vip_test_repair` (`auth`, `end`) SELECT `auth`, `end` FROM `vip_test` WHERE rowid < %d;", iRowId);
	hTxn.AddQuery(sQuery);
	FormatEx(sQuery, sizeof(sQuery), "INSERT INTO `vip_test_repair` (`auth`, `end`) SELECT `auth`, `end` FROM `vip_test` WHERE rowid > %d;", iRowId);
	hTxn.AddQuery(sQuery);

	hTxn.AddQuery("DROP TABLE `vip_test`;");
	hTxn.AddQuery("ALTER TABLE `vip_test_repair` RENAME TO `vip_test`;");

	g_hDatabase.Execute(hTxn, SQL_TxnSuccess_Repair, SQL_TxnFailure_Repair, hPack);
}

public void SQL_TxnSuccess_Repair(Database hDb, DataPack hPack, int iNumQueries, DBResultSet[] hResults, any[] queryData)
{
	char sAuth[32];
	hPack.Reset();
	hPack.ReadString(sAuth, sizeof(sAuth));
	int iRowId = hPack.ReadCell();
	delete hPack;

	g_bRepairing = false;
	LogMessage("SQLite repair: table vip_test rebuilt without its damaged row (rowid %d, %s).", iRowId, sAuth);
}

public void SQL_TxnFailure_Repair(Database hDb, DataPack hPack, int iNumQueries, const char[] sError, int iFailIndex, any[] queryData)
{
	delete hPack;

	g_bRepairing = false;
	g_bRepairDisabled = true;
	LogError("SQLite repair: rebuilding table vip_test failed at query %d: %s. Repair the database file manually.", iFailIndex, sError);
}

public void DB_OnConnect(Database db, const char[] sError, any data)
{
	g_bConnecting = false;

	if (db == null || sError[0])
	{
		delete db;
		LogError("DB Connect failed: %s. Retrying in %.0f seconds.", sError, g_fReconnectInterval);
		ScheduleReconnect();
		return;
	}

	g_hDatabase = db;

	char sDriver[16];
	db.Driver.GetIdentifier(sDriver, sizeof(sDriver));

	g_bDBMySQL = (strcmp(sDriver, "mysql", false) == 0);

	if (g_bDBMySQL)
	{
		char sQuery[256];
		Format(sQuery, sizeof(sQuery), "SET NAMES \"%s\"", DB_CHARSET);
		g_hDatabase.Query(SQL_Callback_ErrorCheck, sQuery);

		Format(sQuery, sizeof(sQuery), "SET CHARSET \"%s\"", DB_CHARSET);
		g_hDatabase.Query(SQL_Callback_ErrorCheck, sQuery);
	}
	
	CreateTables();

	// Load players who joined while the database was unavailable
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && IsClientAuthorized(i))
		{
			OnClientPostAdminCheck(i);
		}
	}
}

public void SQL_Callback_ErrorCheck(Database owner, DBResultSet hndl, const char[] sError, any data)
{
	if (sError[0])
	{
		HandleQueryError("SQL_Callback_ErrorCheck", sError);
	}
}

stock void CreateTables()
{
	if (g_bDBMySQL)
	{
		char sQuery[512];
		Format(sQuery, sizeof(sQuery), "CREATE TABLE IF NOT EXISTS `vip_test` (\
										`auth` VARCHAR(24) NOT NULL, \
										`end` INT(10) UNSIGNED NOT NULL, \
										PRIMARY KEY(`auth`)) \
										DEFAULT CHARSET=%s COLLATE=%s;", DB_CHARSET, DB_COLLATION);
		g_hDatabase.Query(SQL_Callback_ErrorCheck, sQuery);
	}
	else
	{
		g_hDatabase.Query(SQL_Callback_ErrorCheck, "CREATE TABLE IF NOT EXISTS `vip_test` (\
																		`auth` VARCHAR(24) NOT NULL PRIMARY KEY, \
																		`end` INTEGER UNSIGNED NOT NULL);");
	}
}

public Action ClearTestVIP_CMD(int iClient, int args)
{
	if (iClient)
	{
		if (g_hDatabase == null)
		{
			VIP_PrintToChatClient(iClient, "%t", "VIP_DB_UNAVAILABLE");
			return Plugin_Handled;
		}

		g_hDatabase.Query(SQL_Callback_DropTable, "DROP TABLE `vip_test`;");
	}
	return Plugin_Handled;
}

public void SQL_Callback_DropTable(Database hOwner, DBResultSet hQuery, const char[] sError, any data)
{
	if (hQuery == null)
	{
		HandleQueryError("SQL_Callback_DropTable", sError);
		return;
	}

	CreateTables();
}

public Action TestVIP_CMD(int iClient, int args)
{
	if (iClient)
	{
		if(VIP_IsClientVIP(iClient))
		{
			VIP_PrintToChatClient(iClient, "%t", "VIP_ALREADY");
			return Plugin_Handled;
		}

		if (g_hDatabase == null)
		{
			VIP_PrintToChatClient(iClient, "%t", "VIP_DB_UNAVAILABLE");
			return Plugin_Handled;
		}

		char sQuery[256], sAuth[32];
		//	GetClientAuthString(iClient, sAuth, sizeof(sAuth));
		//	GetClientAuthId(iClient, AuthId_Steam2, sAuth, sizeof(sAuth));
		if (!GetClientAuthId(iClient, AuthId_Steam2, sAuth, sizeof(sAuth), true))
		{
			VIP_PrintToChatClient(iClient, "%t", "VIP_AUTH_FAILED");
			return Plugin_Handled;
		}
		else
		{
			FormatEx(sQuery, sizeof(sQuery), "SELECT `end` FROM `vip_test` WHERE `auth` = '%s' LIMIT 1;", sAuth);
			g_hDatabase.Query(SQL_Callback_SelectClient, sQuery, GetClientUserId(iClient));
		}
	}
	return Plugin_Handled;
}

public void SQL_Callback_SelectClient(Database hOwner, DBResultSet hQuery, const char[] sError, any UserID)
{
	int iClient = GetClientOfUserId(UserID);
	if (hQuery == null)
	{
		HandleQueryError("SQL_Callback_SelectClient", sError);
		if (iClient)
		{
			VIP_PrintToChatClient(iClient, "%t", "VIP_DB_UNAVAILABLE");

			if (IsCorruptionError(sError))
			{
				RepairClientRow(iClient);
			}
		}
		return;
	}

	if (iClient)
	{
		if(hQuery.FetchRow())
		{
			if(g_iTestInterval > 0)
			{
				int iIntervalSeconds = hQuery.FetchInt(0)+VIP_TimeToSeconds(g_iTestInterval),
				iTime = GetTime();
				if(iTime > iIntervalSeconds)
				{
					GiveVIPToClient(iClient, true);
				}
				else
				{
					char sTime[64];
					if(VIP_GetTimeFromStamp(sTime, sizeof(sTime), iIntervalSeconds-iTime, iClient))
					{
						VIP_PrintToChatClient(iClient, "%t", "VIP_RENEWAL_IS_NOT_AVAILABLE_YET", sTime);
					}
				}
			}
			else
			{
				VIP_PrintToChatClient(iClient, "%t", "VIP_RENEWAL_IS_DISABLED");
			}
		}
		else
		{
			GiveVIPToClient(iClient);
		}
	}
}

public void SQL_Callback_InsertClient(Database hOwner, DBResultSet hQuery, const char[] sError, any data)
{
	if (hQuery == null)
	{
		HandleQueryError("SQL_Callback_InsertClient", sError);
		return;
	}
}

public void OnClientPostAdminCheck(int iClient)
{
	if (g_hDatabase == null)
	{
		// Client will be loaded once the database connection is back
		return;
	}

	if(IsFakeClient(iClient) == false)
	{
		char sQuery[256], sAuth[32];
		GetClientAuthId(iClient, AuthId_Steam2, sAuth, sizeof(sAuth));
		FormatEx(sQuery, sizeof(sQuery), "SELECT `end` FROM `vip_test` WHERE `auth` = '%s' LIMIT 1;", sAuth);
		g_hDatabase.Query(SQL_Callback_SelectClientAuthorized, sQuery, GetClientUserId(iClient));
	}
}

public void SQL_Callback_SelectClientAuthorized(Database hOwner, DBResultSet hQuery, const char[] sError, any UserID)
{
	int iClient = GetClientOfUserId(UserID);
	if (hQuery == null)
	{
		HandleQueryError("SQL_Callback_SelectClientAuthorized", sError);
		if (iClient && IsCorruptionError(sError))
		{
			RepairClientRow(iClient);
		}
		return;
	}

	if (iClient)
	{
		if(hQuery.FetchRow())
		{
			int iEnd, iTime;
			if((iEnd = hQuery.FetchInt(0)) > (iTime = GetTime()) && !VIP_IsClientVIP(iClient))
			{
				VIP_GiveClientVIP(_, iClient, iEnd - iTime, g_sTestGroup, false);
			}
		}
	}
}

stock void GiveVIPToClient(int iClient, bool bUpdate = false)
{
	if (VIP_IsClientVIP(iClient))
	{
		VIP_PrintToChatClient(iClient, "%t", "VIP_ALREADY");
		return;
	}

	// Don't give VIP status if we can't save it
	if (g_hDatabase == null)
	{
		VIP_PrintToChatClient(iClient, "%t", "VIP_DB_UNAVAILABLE");
		return;
	}

	int iSeconds;
	char sQuery[256], sAuth[32];
	iSeconds = VIP_TimeToSeconds(g_iTestTime);
	VIP_GiveClientVIP(_, iClient, iSeconds, g_sTestGroup, false);
	VIP_GetTimeFromStamp(sQuery, sizeof(sQuery), iSeconds, LANG_SERVER);

	GetClientAuthId(iClient, AuthId_Steam2, sAuth, sizeof(sAuth));
	
	VIP_LogMessage("Player %N (%s) received a VIP-Test status (Group: %s, Duration: %s)", iClient, sAuth, g_sTestGroup, sQuery);

	if(bUpdate)
	{
		FormatEx(sQuery, sizeof(sQuery), "UPDATE `vip_test` SET `end` = '%i' WHERE `auth` = '%s';", GetTime()+iSeconds, sAuth);
	}
	else
	{
		FormatEx(sQuery, sizeof(sQuery), "INSERT INTO `vip_test` (`auth`, `end`) VALUES ('%s', '%i');", sAuth, GetTime()+iSeconds);
	}

	g_hDatabase.Query(SQL_Callback_InsertClient, sQuery);
}
