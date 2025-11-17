program ybb;

{$mode objfpc}{$H+}

uses
  SysUtils, Classes, Process, BaseUnix, Unix, Sockets, Dos;

const
  MAX_CONTACTS = 32;
  CHECK_INTERVAL = 10; // seconds between checks

type
  TContact = record
    IP: string;
    Host: string;
    User: string;
    AddrProcess: TProcess;
    ServiceProcess: TProcess;
    IsActive: Boolean;
  end;

var
  Contacts: array[0..MAX_CONTACTS-1] of TContact;
  NumContacts: Integer;
  Running: Boolean = True;

// Check if an IPv6 address is reachable on port 5298
function IsReachable(const IP: string): Boolean;
var
  Sock: LongInt;
  Addr6: TInetSockAddr6;
  TimeVal: TTimeVal;
  ConnResult: Integer;
begin
  Result := False;

  // Create IPv6 socket
  Sock := fpSocket(AF_INET6, SOCK_STREAM, 0);
  if Sock < 0 then
    Exit;

  try
    FillChar(Addr6, SizeOf(Addr6), 0);
    Addr6.sin6_family := AF_INET6;
    Addr6.sin6_port := htons(5298);

    // Convert string IP to IPv6 address
    if StrToHostAddr6(IP).s6_addr32[0] = 0 then
    begin
      fpClose(Sock);
      Exit;
    end;
    Addr6.sin6_addr := StrToHostAddr6(IP);

    // Set timeout
    TimeVal.tv_sec := 2;
    TimeVal.tv_usec := 0;
    fpSetSockOpt(Sock, SOL_SOCKET, SO_RCVTIMEO, @TimeVal, SizeOf(TimeVal));
    fpSetSockOpt(Sock, SOL_SOCKET, SO_SNDTIMEO, @TimeVal, SizeOf(TimeVal));

    // Try to connect
    ConnResult := fpConnect(Sock, @Addr6, SizeOf(Addr6));
    Result := (ConnResult = 0);
  finally
    fpClose(Sock);
  end;
end;

// Start avahi processes for a contact
procedure StartAvahi(var Contact: TContact);
var
  HostName: string;
  ServiceName: string;
  HostArg: string;
begin
  if Contact.IsActive then
    Exit;

  WriteLn(Format('Advertising remote contact %s@%s (%s) as local',
    [Contact.User, Contact.Host, Contact.IP]));

  // Start avahi-publish-address
  HostName := Contact.Host + '.local';
  Contact.AddrProcess := TProcess.Create(nil);
  Contact.AddrProcess.Executable := 'avahi-publish-address';
  Contact.AddrProcess.Parameters.Add('-a');
  Contact.AddrProcess.Parameters.Add(HostName);
  Contact.AddrProcess.Parameters.Add(Contact.IP);
  Contact.AddrProcess.Execute;

  // Small delay
  Sleep(100);

  // Start avahi-publish-service
  ServiceName := Contact.User + '@' + Contact.Host;
  HostArg := '--host=' + HostName;

  Contact.ServiceProcess := TProcess.Create(nil);
  Contact.ServiceProcess.Executable := 'avahi-publish-service';
  Contact.ServiceProcess.Parameters.Add(ServiceName);
  Contact.ServiceProcess.Parameters.Add('_presence._tcp');
  Contact.ServiceProcess.Parameters.Add('5298');
  Contact.ServiceProcess.Parameters.Add(HostArg);
  Contact.ServiceProcess.Parameters.Add(Contact.IP);
  Contact.ServiceProcess.Execute;

  Contact.IsActive := True;
end;

// Stop avahi processes for a contact
procedure StopAvahi(var Contact: TContact);
begin
  if not Contact.IsActive then
    Exit;

  WriteLn(Format('Removing advertisement for %s@%s',
    [Contact.User, Contact.Host]));

  if Assigned(Contact.AddrProcess) then
  begin
    if Contact.AddrProcess.Running then
      Contact.AddrProcess.Terminate(0);
    FreeAndNil(Contact.AddrProcess);
  end;

  if Assigned(Contact.ServiceProcess) then
  begin
    if Contact.ServiceProcess.Running then
      Contact.ServiceProcess.Terminate(0);
    FreeAndNil(Contact.ServiceProcess);
  end;

  Contact.IsActive := False;
end;

// Load contacts from config file
function LoadConfig(const FileName: string): Integer;
var
  ConfigFile: TextFile;
  Line: string;
  Parts: TStringList;
begin
  Result := 0;
  NumContacts := 0;

  if not FileExists(FileName) then
  begin
    WriteLn('Error: Config file not found: ', FileName);
    Exit(-1);
  end;

  Parts := TStringList.Create;
  try
    AssignFile(ConfigFile, FileName);
    Reset(ConfigFile);

    while not EOF(ConfigFile) and (NumContacts < MAX_CONTACTS) do
    begin
      ReadLn(ConfigFile, Line);

      // Skip comments and empty lines
      if (Length(Line) = 0) or (Line[1] = '#') then
        Continue;

      // Parse CSV format: ip,host,user
      Parts.Clear;
      Parts.Delimiter := ',';
      Parts.DelimitedText := Line;

      if Parts.Count = 3 then
      begin
        Contacts[NumContacts].IP := Parts[0];
        Contacts[NumContacts].Host := Parts[1];
        Contacts[NumContacts].User := Parts[2];
        Contacts[NumContacts].AddrProcess := nil;
        Contacts[NumContacts].ServiceProcess := nil;
        Contacts[NumContacts].IsActive := False;

        WriteLn(Format('Added contact: %s@%s (%s)',
          [Parts[2], Parts[1], Parts[0]]));
        Inc(NumContacts);
      end;
    end;

    CloseFile(ConfigFile);
    WriteLn('Loaded ', NumContacts, ' contacts');
    Result := NumContacts;
  finally
    Parts.Free;
  end;
end;

// Signal handler
procedure SignalHandler(Sig: LongInt); cdecl;
begin
  Running := False;
end;

// Cleanup all avahi processes
procedure CleanupAll;
var
  I: Integer;
begin
  WriteLn;
  WriteLn('Cleaning up...');
  for I := 0 to NumContacts - 1 do
    StopAvahi(Contacts[I]);
end;

// Main program
var
  I, J: Integer;
  Reachable: Boolean;
begin
  // Check command line arguments
  if ParamCount <> 1 then
  begin
    WriteLn('Usage: ', ParamStr(0), ' <config_file>');
    WriteLn('Config file format: ip,host,user (one per line)');
    WriteLn;
    WriteLn('Example:');
    WriteLn('# Remote contacts to advertise as local');
    WriteLn('201:1234:cf40:54ee:9756:dfa0:7ba1:ada0,pinephone,inky');
    Halt(1);
  end;

  // Check if running as root
  if fpGetUID <> 0 then
  begin
    WriteLn('Warning: Not running as root. avahi-publish may fail.');
    WriteLn('Consider running with: doas ', ParamStr(0), ' ', ParamStr(1));
  end;

  // Load configuration
  if LoadConfig(ParamStr(1)) < 0 then
    Halt(1);

  // Set up signal handlers
  fpSignal(SIGINT, @SignalHandler);
  fpSignal(SIGTERM, @SignalHandler);

  WriteLn('Starting Yggdrasil-Bonjour bridge...');
  WriteLn('Checking connectivity every ', CHECK_INTERVAL, ' seconds');

  // Main loop
  while Running do
  begin
    for I := 0 to NumContacts - 1 do
    begin
      Reachable := IsReachable(Contacts[I].IP);

      if Reachable and not Contacts[I].IsActive then
      begin
        // Contact became reachable
        StartAvahi(Contacts[I]);
      end
      else if not Reachable and Contacts[I].IsActive then
      begin
        // Contact became unreachable
        StopAvahi(Contacts[I]);
      end;
    end;

    // Wait before next check
    for J := 0 to CHECK_INTERVAL - 1 do
    begin
      if not Running then
        Break;
      Sleep(1000);
    end;
  end;

  // Cleanup
  CleanupAll;
end.

