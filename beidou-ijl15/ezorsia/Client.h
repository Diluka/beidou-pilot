#pragma once
class Client
{
public:
	static void UpdateGameStartup();
	static void EnableNewIGCipher();
	static void UpdateResolution();
	static void UpdateLogin();
	static void FixMouseWheel();
	static void Chinese();
	static void LongQuickSlot();
	static void FixDateFormat();
	static void FixItemType();
	static void JumpCap();
	static void FixChatPosHook();
	static void NoPassword();
	static void MoreHook();
	static void WorldMap();
	static void RefreshRate(); 
	static void DeleteChar();
	// 现金商城窗口绘制原点来自本文件同一补丁常量；客户端打开商城后窗口缓存的图层位置
	// 可能停留在旧布局，商城内点击必须使用这些绘制原点。
	struct CashShopLayout
	{
		int gridLeft;
		int gridTop;
		int tabsLeft;
		int tabsTop;
		int bottomLeft;
		int bottomTop;
	};
	static CashShopLayout CashShopLayoutOffsets();
	static const int m_nIGCipherHash = 0XC65053F2;
	static int m_nGameHeight;
	static int m_nGameWidth;
	static int MsgAmount;
	static bool CustomLoginFrame;
	static bool WindowedMode;
	static bool RemoveLogos;
	static int setDamageCap;
	static int setMAtkCap;
	static int setAccCap;
	static int setAvdCap;
	static double setAtkOutCap;
	static bool useTubi;
	static bool bigLoginFrame;
	static bool SwitchChinese;
	static bool debug;
	static bool noPassword;
	static bool climbSpeedAuto;
	static float climbSpeed;
	static int speedMovementCap;
	static unsigned char imeType;
	static DWORD jumpCap;
	static std::string ServerIP_AddressFromINI;
	static int serverIP_Port;
	static bool talkRepeat;
	static int talkTime;
};