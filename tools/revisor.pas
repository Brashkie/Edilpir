{ Revisor de proyectos `.edil`.

  Lee el formato por su cuenta, sin compartir código con Edilpir, para que un fallo
  del lector o del escritor principal no se tape a sí mismo. No modifica nada.

    revisor archivo.edil          resumen de lo que contiene
    revisor -b uno.edil dos.edil  una línea por archivo

  Termina con 0 si todo está bien, 1 si algún archivo no es válido, 2 si alguno se
  puede abrir pero tiene cosas que Edilpir nunca escribe, y 3 si se usa mal. }
program revisor;

{$mode objfpc}{$H+}{$modeswitch advancedrecords}
{ Los contadores vienen del archivo: se comprueban siempre. }
{$R+}{$Q+}

uses
  {$ifdef windows} Windows, {$endif}
  SysUtils;

const
  Magic: array[0..7] of AnsiChar = 'EDILPIR'#0;
  None = $FFFFFFFF;
  MaxFrame = 100000;
  MaxBones = 255;

type
  EBad = class(Exception);

  { Parte del archivo que queda por leer. }
  TReader = record
    Data: PByte;
    Left: Int64;
    function Take(Size: Int64): PByte;
    function Whole: LongWord;
    function Many(Size: Int64): PByte;
    procedure Numbers(Count: Int64);
    procedure Within(Count: Int64; Limit: Single);
    function Text: AnsiString;
  end;

  TMesh = record
    Positions, Triangles, Sizes, Corners: PByte;
    Vertices, TriangleCount, Faces, CornerCount, Uvs: Int64;
    Polygons, Mapped, Used: Boolean;
  end;

  TObject = record
    Name: AnsiString;
    Id, Mesh: LongWord;
    Keys, Tints, Bones: LongWord;
    Hidden, Modified, Weighted, Physical: Boolean;
  end;

  TChecker = record
    Meshes: array of TMesh;
    Objects: array of TObject;
    Images: array of AnsiString;
    Notes: array of AnsiString;
    Version, Next, Last, Rate, CameraKeys: LongWord;
    Seen: AnsiString;
    Sounds: LongWord;
    { Nodos de la composición. }
    Steps: LongWord;
    ClipKeys: array of LongWord;
    WorldKeys: LongWord;
    procedure Note(const What: AnsiString);
    function Track(var R: TReader; Width: Integer): LongWord;
    procedure Slope(var R: TReader; Width: Integer);
    procedure Image(Index: LongWord);
    procedure ReadMesh(var R: TReader);
    procedure ReadPolygons(var R: TReader);
    procedure ReadObjects(var R: TReader);
    procedure ReadLook(var R: TReader);
    procedure ReadMotion(var R: TReader);
    procedure ReadSlopes(var R: TReader);
    procedure ReadTints(var R: TReader);
    procedure ReadOther(var R: TReader);
    procedure ReadBones(var R: TReader);
    procedure ReadWeights(var R: TReader);
    procedure ReadPhysics(var R: TReader);
    procedure ReadNodes(var R: TReader);
    procedure ReadActs(var R: TReader);
    procedure ReadHair(var R: TReader);
    procedure ReadComb(var R: TReader);
    procedure ReadSwarm(var R: TReader);
    procedure ReadSounds(var R: TReader);
    procedure ReadClips(var R: TReader);
    procedure ReadComposition(var R: TReader);
    procedure ReadOwn(var R: TReader; Before, Reals, After: Integer; const Name: AnsiString);
    procedure Block(const Tag: AnsiString; var R: TReader);
    procedure CheckMesh(Index: Integer);
    procedure Check(Data: PByte; Size: Int64);
    function Summary: AnsiString;
  end;

var
  Table: array[Byte] of LongWord;

procedure Bad(const Why: AnsiString);
begin
  raise EBad.Create(Why);
end;

{ ------------------------------------------------------------------- lectura }

{ Por bytes: sirve igual en un procesador que los ordene al revés. }
function WordAt(P: PByte; Index: Int64): LongWord; inline;
begin
  P := P + Index * 4;
  Result := P[0] or LongWord(P[1]) shl 8 or LongWord(P[2]) shl 16 or LongWord(P[3]) shl 24;
end;

function NumberAt(P: PByte; Index: Int64): Single; inline;
var
  Bits: LongWord;
begin
  Bits := WordAt(P, Index);
  Move(Bits, Result, 4);
end;

function TReader.Take(Size: Int64): PByte;
begin
  if (Size < 0) or (Size > Left) then Bad('el archivo está incompleto');
  Result := Data;
  Data := Data + Size;
  Left := Left - Size;
end;

function TReader.Whole: LongWord;
begin
  Result := WordAt(Take(4), 0);
end;

{ Datos de 32 bits seguidos. }
function TReader.Many(Size: Int64): PByte;
begin
  Result := Take(Size * 4);
end;

procedure Finite(P: PByte; Count: Int64);
var
  I: Int64;
begin
  I := 0;
  while I < Count do
  begin
    if WordAt(P, I) and $7F800000 = $7F800000 then Bad('número no finito');
    Inc(I);
  end;
end;

procedure TReader.Numbers(Count: Int64);
begin
  Finite(Many(Count), Count);
end;

{ Números que no pasan de un límite, con cualquier signo. }
procedure TReader.Within(Count: Int64; Limit: Single);
var
  I: Int64;
  P: PByte;
  Bits: LongWord;
  Value: Single absolute Bits;
begin
  P := Many(Count);
  Finite(P, Count);
  I := 0;
  while I < Count do
  begin
    Bits := WordAt(P, I);
    if Abs(Value) > Limit then Bad('número demasiado grande');
    Inc(I);
  end;
end;

function TReader.Text: AnsiString;
var
  Size: LongWord;
begin
  Size := Whole;
  if Size > Left then Bad('el archivo está incompleto');
  SetString(Result, PAnsiChar(Take(Size)), Size);
end;

procedure MakeTable;
var
  I, K: Integer;
  C: LongWord;
begin
  for I := 0 to 255 do
  begin
    C := I;
    for K := 1 to 8 do
      if Odd(C) then C := (C shr 1) xor $EDB88320 else C := C shr 1;
    Table[I] := C;
  end;
end;

function Crc(Start: LongWord; P: PByte; Size: Int64): LongWord;
var
  Stop: PByte;
begin
  Result := not Start;
  Stop := P + Size;
  while P < Stop do
  begin
    Result := Table[(Result xor P^) and $FF] xor (Result shr 8);
    Inc(P);
  end;
  Result := not Result;
end;

{ ------------------------------------------------------------------- bloques }

procedure TChecker.Note(const What: AnsiString);
var
  I: Integer;
begin
  for I := 0 to High(Notes) do if Notes[I] = What then Exit;
  SetLength(Notes, Length(Notes) + 1);
  Notes[High(Notes)] := What;
end;

function TChecker.Track(var R: TReader; Width: Integer): LongWord;
var
  I: Int64;
  Key: PByte;
  Frame, Before: LongWord;
begin
  Result := R.Whole;
  Before := 0;
  I := 0;
  while I < Result do
  begin
    Key := R.Many(2 + Width);
    Frame := WordAt(Key, 0);
    if (I > 0) and (Frame <= Before) then Note('claves desordenadas o repetidas');
    if Frame > MaxFrame then Note('clave fuera del tiempo admitido');
    if WordAt(Key, 1) > 2 then Note('clave con una transición desconocida');
    Finite(Key + 8, Width);
    Before := Frame;
    Inc(I);
  end;
end;

procedure TChecker.Slope(var R: TReader; Width: Integer);
var
  P: PByte;
begin
  P := R.Many(4);
  if WordAt(P, 1) >= Width then Note('pendiente de un valor que no existe');
  if WordAt(P, 2) > 1 then Note('pendiente de un lado que no existe');
  Finite(P + 12, 1);
end;

procedure TChecker.Image(Index: LongWord);
begin
  if (Index <> None) and (Index >= Length(Images)) then Bad('falta una imagen');
end;

procedure TChecker.ReadMesh(var R: TReader);
var
  M: TMesh;
begin
  M := Default(TMesh);
  M.Vertices := R.Whole;
  M.TriangleCount := R.Whole;
  if (M.Vertices + M.TriangleCount) * 12 <> R.Left then Bad('malla con tamaño incorrecto');
  M.Positions := R.Many(M.Vertices * 3);
  Finite(M.Positions, M.Vertices * 3);
  M.Triangles := R.Many(M.TriangleCount * 3);
  SetLength(Meshes, Length(Meshes) + 1);
  Meshes[High(Meshes)] := M;
end;

procedure TChecker.ReadPolygons(var R: TReader);
var
  I, Total: Int64;
  Sides: LongWord;
begin
  if Length(Meshes) = 0 then Bad('polígonos sin malla');
  with Meshes[High(Meshes)] do
  begin
    Faces := R.Whole;
    Sizes := R.Many(Faces);
    Total := 0;
    I := 0;
    while I < Faces do
    begin
      Sides := WordAt(Sizes, I);
      if Sides < 3 then Bad('polígono con menos de tres lados');
      Total := Total + Sides;
      Inc(I);
    end;
    if Total * 4 <> R.Left then Bad('polígonos con tamaño incorrecto');
    CornerCount := Total;
    Corners := R.Many(Total);
    Polygons := True;
  end;
end;

procedure TChecker.ReadObjects(var R: TReader);
var
  I, Stop: Int64;
  K: Integer;
  O: TObject;
  Look, Top: LongWord;
begin
  Next := R.Whole;
  I := Length(Objects);
  Stop := I + R.Whole;
  Top := 0;
  while I < Stop do
  begin
    O := Default(TObject);
    O.Id := R.Whole;
    O.Name := R.Text;
    O.Mesh := R.Whole;
    if O.Mesh >= Length(Meshes) then Bad('objeto sin malla');
    if O.Id >= Next then Bad('identificador de objeto no válido');
    { Suelen ir de menor a mayor: solo se compara con todos si no es así. }
    if (I > 0) and (O.Id <= Top) then
      for K := 0 to Integer(I) - 1 do
        if Objects[K].Id = O.Id then Bad('identificador de objeto repetido');
    if O.Id > Top then Top := O.Id;
    Look := R.Whole;
    if Look > 3 then Note('objeto con marcas desconocidas');
    O.Hidden := Look and 2 <> 0;
    R.Numbers(15);
    Meshes[O.Mesh].Used := True;
    if Length(Objects) = I then SetLength(Objects, I * 2 + 8);
    Objects[I] := O;
    Inc(I);
  end;
  SetLength(Objects, I);
end;

procedure TChecker.ReadLook(var R: TReader);
var
  I: Integer;
begin
  for I := 0 to High(Objects) do
  begin
    R.Numbers(6);
    if R.Whole > 3 then Bad('dibujo de material desconocido');
    Image(R.Whole);
  end;
end;

procedure TChecker.ReadMotion(var R: TReader);
var
  I: Integer;
begin
  Last := R.Whole;
  Rate := R.Whole;
  if (Last < 1) or (Last > MaxFrame) then Note('duración fuera de lo admitido');
  if (Rate < 1) or (Rate > 240) then Note('fotogramas por segundo fuera de lo admitido');
  CameraKeys := Track(R, 6);
  for I := 0 to High(Objects) do Objects[I].Keys := Track(R, 9);
end;

procedure TChecker.ReadSlopes(var R: TReader);
var
  Which: LongWord;
begin
  while R.Left > 0 do
  begin
    Which := R.Whole;
    if Which = 0 then
    begin
      Slope(R, 6);
      if CameraKeys = 0 then Note('pendientes de una cámara sin animación');
      Continue;
    end;
    Slope(R, 9);
    if (Which > Length(Objects)) or (Objects[Which - 1].Keys = 0) then
      Bad('pendientes de una animación que no existe');
  end;
end;

{ El mundo y cada material. }
procedure TChecker.ReadTints(var R: TReader);
var
  I: Integer;
begin
  WorldKeys := Track(R, 13);
  for I := 0 to High(Objects) do Objects[I].Tints := Track(R, 13);
end;

{ Pendientes a mano del mundo, de los materiales y del montaje, en ese orden. }
procedure TChecker.ReadOther(var R: TReader);
var
  Which: LongWord;
  Count: LongWord;
begin
  while R.Left > 0 do
  begin
    Which := R.Whole;
    if Which = 0 then
    begin
      Slope(R, 13);
      if WorldKeys = 0 then Note('pendientes de un mundo sin animación');
      Continue;
    end;
    if Which <= Length(Objects) then
    begin
      Slope(R, 13);
      Count := Objects[Which - 1].Tints;
    end
    else
    begin
      Slope(R, 8);
      Which := Which - 1 - Length(Objects);
      if Which >= Length(ClipKeys) then Bad('pendientes de una animación que no existe');
      Count := ClipKeys[Which];
    end;
    if Count = 0 then Bad('pendientes de una animación que no existe');
  end;
end;

procedure TChecker.ReadBones(var R: TReader);
var
  I: Integer;
  K, S, Parent, Count: LongWord;
begin
  for I := 0 to High(Objects) do
  begin
    Count := R.Whole;
    if Count > MaxBones then Bad('demasiados huesos');
    Objects[I].Bones := Count;
    K := 0;
    while K < Count do
    begin
      R.Text;
      Parent := R.Whole;
      if (Parent <> None) and (Parent >= K) then Bad('un hueso va antes que su padre');
      R.Numbers(9);
      Track(R, 3);
      S := R.Whole;
      while S > 0 do
      begin
        if (R.Left >= 16) and (WordAt(R.Data, 2) > 1) then Bad('esqueleto no válido');
        Slope(R, 3);
        Dec(S);
      end;
      Inc(K);
    end;
  end;
end;

procedure TChecker.ReadWeights(var R: TReader);
var
  I, K: Integer;
  Left: LongWord;
  P: PByte;
  Part, Sum: Single;
begin
  for I := 0 to High(Objects) do
  begin
    Left := R.Whole;
    if Left = 0 then Continue;
    if (Objects[I].Bones = 0) or (Left <> Meshes[Objects[I].Mesh].Vertices) then
      Bad('los pesos no corresponden a la malla');
    Objects[I].Weighted := True;
    while Left > 0 do
    begin
      P := R.Take(20);
      Finite(P + 4, 4);
      Sum := 0;
      for K := 0 to 3 do
      begin
        Part := NumberAt(P + 4, K);
        if (Part < 0) or ((Part > 0) and (P[K] >= Objects[I].Bones)) then Bad('pesos no válidos');
        Sum := Sum + Part;
      end;
      if not ((Sum > 0.5) and (Sum < 2)) then Bad('pesos no válidos');
      if Abs(Sum - 1) > 0.001 then Note('pesos que no suman uno');
      Dec(Left);
    end;
  end;
end;

procedure TChecker.ReadPhysics(var R: TReader);
var
  I: Integer;
  Kind: LongWord;
begin
  R.Numbers(3);
  for I := 0 to High(Objects) do
  begin
    Kind := R.Whole;
    if Kind > 5 then Bad('física desconocida');
    Objects[I].Physical := Kind > 0;
    R.Numbers(8);
    R.Numbers(Int64(R.Whole) * 3);
  end;
end;

{ Cada nodo usa solo los anteriores, y el último, y solo él, es el resultado. }
function ReadGraph(var R: TReader; const Plugs, Modes: array of Integer; const What: string; Ends: Boolean = True): LongWord;
var
  J, K: Integer;
  Count, Op, From: LongWord;
begin
  Count := R.Whole;
  if Count > 48 then Bad(What);
  Result := Count;
  for J := 1 to Count do
  begin
    Op := R.Whole;
    if (Op > High(Plugs)) or ((Op = 0) <> (Ends and (J = Count))) then Bad(What);
    if R.Whole >= Modes[Op] then Bad(What);
    for K := 0 to 5 do
    begin
      From := R.Whole;
      if (From <> None) and ((From >= J - 1) or not Odd(Plugs[Op] shr K)) then Bad(What);
    end;
    R.Within(14, 1e9);
  end;
end;

{ Las entradas a las que se puede conectar algo, un bit por fila, y las variantes. }
procedure TChecker.ReadNodes(var R: TReader);
const
  Plugs: array[0..12] of Integer = (63, 1, 1, 15, 15, 7, 7, 15, 63, 31, 7, 3, 1);
  Modes: array[0..12] of Integer = (1, 1, 1, 1, 1, 3, 2, 1, 1, 3, 5, 7, 1);
var
  I: Integer;
begin
  for I := 0 to High(Objects) do ReadGraph(R, Plugs, Modes, 'nodos de material no válidos');
end;

{ Lo que hace al jugar. No acaba en un resultado. }
procedure TChecker.ReadActs(var R: TReader);
const
  Plugs: array[0..27] of Integer = (0, 0, 0, 0, 1, 1, 3, 1, 3, 3, 0, 7, 7, 3, 3, 15, 15, 15, 3, 3, 5, 1, 15, 1, 3, 3, 7, 1);
  Modes: array[0..27] of Integer = (1, 3, 15, 1, 3, 1, 1, 2, 3, 3, 7, 1, 1, 7, 1, 2, 1, 3, 3, 1, 1, 3, 2, 2, 1, 5, 4, 2);
var
  I: Integer;
begin
  for I := 0 to High(Objects) do ReadGraph(R, Plugs, Modes, 'comportamiento no válido', False);
end;

{ Los que cambian la imagen entera. }
procedure TChecker.ReadComposition(var R: TReader);
const
  Plugs: array[0..21] of Integer = (1, 0, 0, 1, 0, 1, 1, 25, 7, 3, 1, 1, 1, 3, 1, 1, 1, 1, 1, 0, 0, 1);
  Modes: array[0..21] of Integer = (1, 1, 3, 1, 3, 1, 1, 3, 7, 7, 1, 1, 1, 3, 3, 2, 2, 1, 3, 2, 2, 5);
begin
  Steps := ReadGraph(R, Plugs, Modes, 'composición no válida');
end;

{ Pelos, tramos y quince números; después, los puntos entre los que crece. }
procedure TChecker.ReadHair(var R: TReader);
var
  I: Integer;
  Count: LongWord;
begin
  for I := 0 to High(Objects) do
  begin
    Count := R.Whole;
    if Count > 2 then Bad('pelo desconocido');
    if Count = 0 then Continue;
    R.Whole;
    R.Whole;
    { Desde la versión 2 lleva también el vaivén. }
    R.Numbers(14 + Count);
    R.Numbers(Int64(R.Whole) * 3);
  end;
end;

{ Guías del peinado: sitio, normal, inclinación, largo y alcance. }
procedure TChecker.ReadComb(var R: TReader);
var
  I: Integer;
begin
  for I := 0 to High(Objects) do R.Numbers(Int64(R.Whole) * 11);
end;

{ Cuántas, forma, objeto, suelo y si se ve el que las echa; después, veinte números. }
procedure TChecker.ReadSwarm(var R: TReader);
var
  I, K: Integer;
  Count: LongWord;
begin
  for I := 0 to High(Objects) do
  begin
    Count := R.Whole;
    if Count > 1 then Bad('partículas desconocidas');
    if Count = 0 then Continue;
    for K := 1 to 5 do R.Whole;
    R.Numbers(20);
  end;
end;

{ Un ajuste que cada objeto puede tener o no: enteros, números y más enteros. }
procedure TChecker.ReadSounds(var R: TReader);
var
  I, Count, Channels, Speed, Size: LongWord;
begin
  Count := R.Whole;
  if Count > 16 then Bad('demasiados sonidos');
  Sounds := Count;
  for I := 1 to Count do
  begin
    R.Text;
    Channels := R.Whole;
    Speed := R.Whole;
    R.Whole;
    R.Numbers(1);
    if (Channels = 0) or (Channels > 2) or (Speed = 0) or (Speed > 768000) then Bad('sonido no válido');
    Size := R.Whole;
    R.Take(Int64(Size) * 2);
    if (Size = 0) or (Size mod Channels <> 0) then Bad('sonido no válido');
  end;
end;

{ Lo que se ve encima de la escena: imágenes, vídeos, títulos y colores. }
procedure TChecker.ReadClips(var R: TReader);
var
  I, K, Count, Kind, Blend: LongWord;
  Data: AnsiString;
begin
  Count := R.Whole;
  if Count > 24 then Bad('demasiadas cosas en el montaje');
  ClipKeys := nil;
  SetLength(ClipKeys, Count);
  for I := 1 to Count do
  begin
    R.Text;
    Kind := R.Whole;
    { Cuándo empieza y cuánto dura: el programa recorta lo que se pase. }
    for K := 1 to 2 do R.Whole;
    Blend := R.Whole;
    R.Numbers(13);
    Data := R.Text;
    if (Kind = 0) or (Kind > 4) or (Blend > 4) then Bad('montaje no válido');
    if (Data <> '') <> (Kind <= 2) then Bad('montaje no válido');
  end;
end;

procedure TChecker.ReadOwn(var R: TReader; Before, Reals, After: Integer; const Name: AnsiString);
var
  I, K: Integer;
  Count: LongWord;
begin
  for I := 0 to High(Objects) do
  begin
    Count := R.Whole;
    if Count > 1 then Bad(Name + ' desconocidos');
    if Count = 0 then Continue;
    for K := 1 to Before do R.Whole;
    R.Numbers(Reals);
    for K := 1 to After do R.Whole;
  end;
end;

procedure TChecker.Block(const Tag: AnsiString; var R: TReader);
var
  I, K: Integer;
  Same: LongWord;
  Script: AnsiString;
  P: PByte;
begin
  { Una malla o una imagen es un bloque; de lo demás solo hay uno. }
  if Pos(Tag, 'MALL POLI UVS  IMAG') = 0 then
  begin
    if Pos(Tag, Seen) > 0 then Note('bloque «' + Trim(Tag) + '» repetido');
    Seen := Seen + Tag + ' ';
  end;
  case Tag of
    'MALL': ReadMesh(R);
    'POLI': ReadPolygons(R);
    'UVS ':
      begin
        if Length(Meshes) = 0 then Bad('UV sin malla');
        with Meshes[High(Meshes)] do
        begin
          if R.Left <> TriangleCount * 24 then Bad('UV con tamaño incorrecto');
          Uvs := TriangleCount;
          Mapped := True;
          R.Numbers(Uvs * 6);
        end;
      end;
    'OBJS': ReadObjects(R);
    'IMAG':
      begin
        SetLength(Images, Length(Images) + 1);
        Images[High(Images)] := R.Text;
        P := R.Data;
        if (R.Left < 4) or ((WordAt(P, 0) <> $474E5089) and (WordAt(P, 0) and $FFFFFF <> $FFD8FF)) then
          Bad('la imagen «' + Images[High(Images)] + '» no es PNG ni JPEG');
        R.Take(R.Left);
      end;
    'ASPE': ReadLook(R);
    'MODI':
      for I := 0 to High(Objects) do
      begin
        P := R.Many(3);
        Objects[I].Modified := (WordAt(P, 0) and 7 <> 0) or (WordAt(P, 1) > 0) or (WordAt(P, 2) > 1);
        if WordAt(P, 0) > 7 then Note('espejo por un eje que no existe');
        R.Numbers(3);
      end;
    'MOD2':
      for I := 0 to High(Objects) do
      begin
        P := R.Many(8);
        for K := 0 to 7 do if not (K in [1, 3, 6]) then Finite(P + K * 4, 1);
        if WordAt(P, 3) > 2 then Note('eje que no existe');
        if (NumberAt(P, 0) > 0) or (NumberAt(P, 2) <> 0) or (NumberAt(P, 4) <> 0) or (NumberAt(P, 5) <> 0)
          or (WordAt(P, 6) > 1) then Objects[I].Modified := True;
      end;
    'MOD3':
      for I := 0 to High(Objects) do
      begin
        P := R.Many(4);
        Finite(P, 4);
        if (NumberAt(P, 0) <> 0) or (NumberAt(P, 2) <> 0) then Objects[I].Modified := True;
      end;
    'MAPA': for I := 0 to High(Objects) do if R.Whole > 1 then Note('marca de UV desconocida');
    'MAPS':
      for I := 0 to High(Objects) do
      begin
        for K := 1 to 3 do Image(R.Whole);
        R.Numbers(1);
      end;
    'ANIM': ReadMotion(R);
    'CURV': ReadSlopes(R);
    'TINT': ReadTints(R);
    'PEND': ReadOther(R);
    'HUES': ReadBones(R);
    'PESO': ReadWeights(R);
    'MUND': R.Numbers(4);
    'AIRE': R.Numbers(1);
    'LENT': R.Numbers(8);
    'SONI': ReadSounds(R);
    'SONC': R.Numbers(Sounds * 4);
    'CLIP': ReadClips(R);
    'CLAV': for I := 0 to High(ClipKeys) do ClipKeys[I] := Track(R, 8);
    'FISI': ReadPhysics(R);
    'SOLI':
      for I := 0 to High(Objects) do
      begin
        R.Whole;
        if R.Whole > 2 then Bad('sólido desconocido');
      end;
    { De quién depende cada uno, y dónde estaba el padre. }
    'PADR':
      for I := 0 to High(Objects) do
      begin
        R.Whole;
        R.Numbers(9);
      end;
    { Lo que hace al jugar. }
    'PAPL':
      for I := 0 to High(Objects) do
      begin
        if R.Whole > 8 then Bad('papel desconocido');
        if R.Whole > 2 then Bad('eje que no existe');
        R.Numbers(2);
      end;
    { Su script. El que ya ha salido en otro no se repite. }
    'GUIO':
      for I := 0 to High(Objects) do
      begin
        Same := R.Whole;
        if Same <> $FFFFFFFF then
        begin
          if Same >= LongWord(I) then Bad('script no válido');
          Continue;
        end;
        Script := R.Text;
        if (Script <> '') and not (Script[1] in ['c', 'z', 's', 'f']) then Bad('lenguaje de script desconocido');
      end;
    'NODO': ReadNodes(R);
    'HACE': ReadActs(R);
    'COMP': ReadComposition(R);
    'COMC': for K := 1 to Steps do Track(R, 12);
    'PELO': ReadHair(R);
    'PEIN': ReadComb(R);
    'PART': ReadSwarm(R);
    'CLON': ReadOwn(R, 8, 30, 0, 'clones');
    'TEXT': ReadOwn(R, 0, 4, 1, 'textos');
    'LINE': ReadOwn(R, 2, 5, 2, 'curvas');
    'NUDO':
      for I := 0 to High(Objects) do
        for K := 1 to R.Whole do
        begin
          R.Numbers(4);
          R.Whole;
        end;
    'FIN ': ;
  else
    Note('bloque desconocido «' + Trim(Tag) + '»');
    Exit;
  end;
  if R.Left > 0 then Note('sobran datos en «' + Trim(Tag) + '»');
end;

{ --------------------------------------------------------------- comprobación }

procedure TChecker.CheckMesh(Index: Integer);

  procedure Within(P: PByte; Count, Limit: Int64);
  var
    I: Int64;
  begin
    I := 0;
    while I < Count do
    begin
      if WordAt(P, I) >= Limit then Bad('una cara usa un vértice inexistente');
      Inc(I);
    end;
  end;

begin
  with Meshes[Index] do
  begin
    if not Used then Note('malla que no usa ningún objeto');
    if not Polygons then
    begin
      Within(Triangles, TriangleCount * 3, Vertices);
      Exit;
    end;
    Within(Corners, CornerCount, Vertices);
    { Un polígono de n lados son n - 2 triángulos. }
    if TriangleCount <> CornerCount - 2 * Faces then
    begin
      if Mapped then Bad('el número de UV no corresponde a la malla');
      Note('los triángulos no corresponden a los polígonos');
    end;
  end;
end;

procedure TChecker.Check(Data: PByte; Size: Int64);
var
  F, R: TReader;
  Tag: AnsiString;
  Head, Body: PByte;
  Length_: QWord;
  Sum: LongWord;
  I: Integer;
begin
  if (Size < 8) or (CompareByte(Data^, Magic, 8) <> 0) then Bad('no es un proyecto de Edilpir');
  F.Data := Data + 8;
  F.Left := Size - 8;
  Version := F.Whole;
  if (Version < 1) or (Version > 2) then Bad('versión de formato no compatible');
  Last := 100;
  Rate := 24;
  repeat
    Head := F.Take(12);
    SetString(Tag, PAnsiChar(Head), 4);
    Length_ := QWord(WordAt(Head, 2)) shl 32 or WordAt(Head, 1);
    if Length_ > QWord(F.Left) then Bad('el archivo está incompleto');
    R.Left := Length_;
    Body := F.Take(R.Left);
    R.Data := Body;
    Sum := 0;
    { La versión 1 no incluía la etiqueta. }
    if Version > 1 then Sum := Crc(0, Head, 4);
    if Crc(Sum, Body, R.Left) <> F.Whole then Bad('los datos están dañados (CRC incorrecto)');
    Block(Tag, R);
  until Tag = 'FIN ';
  if F.Left > 0 then Note('sobran datos al final');
  for I := 0 to High(Meshes) do CheckMesh(I);
end;

function TChecker.Summary: AnsiString;
var
  I: Integer;
  Points, Sides, Pieces: Int64;
  Line: AnsiString;

  procedure Say(const S: AnsiString);
  begin
    Result := Result + S + LineEnding;
  end;

begin
  Result := '';
  Points := 0;
  Sides := 0;
  Pieces := 0;
  for I := 0 to High(Meshes) do with Meshes[I] do
  begin
    Points := Points + Vertices;
    Pieces := Pieces + TriangleCount;
    if Polygons then Sides := Sides + Faces else Sides := Sides + TriangleCount;
  end;
  Say(Format('  mallas: %d (%d vértices, %d caras, %d triángulos)', [Length(Meshes), Points, Sides, Pieces]));
  Say(Format('  tiempo: %d fotogramas a %d por segundo, %d claves de cámara', [Last, Rate, CameraKeys]));
  for I := 0 to High(Images) do Say('  imagen: ' + Images[I]);
  Say(Format('  objetos: %d', [Length(Objects)]));
  for I := 0 to High(Objects) do with Objects[I] do
  begin
    if I = 40 then
    begin
      Say(Format('    … y %d más', [Length(Objects) - I]));
      Break;
    end;
    Line := Format('    %s: malla %d', [Name, Mesh + 1]);
    if Hidden then Line := Line + ', oculto';
    if Modified then Line := Line + ', con modificadores';
    if Keys > 0 then Line := Line + Format(', %d claves', [Keys]);
    if Bones > 0 then Line := Line + Format(', %d huesos', [Bones]);
    if Weighted then Line := Line + ' con pesos a mano';
    if Physical then Line := Line + ', con física';
    Say(Line);
  end;
end;

{ ------------------------------------------------------------------ programa }

function Load(const Path: AnsiString): TBytes;
var
  F: THandle;
  Size, Done, Step: Int64;
begin
  Result := nil;
  F := FileOpen(Path, fmOpenRead or fmShareDenyNone);
  if F = THandle(-1) then Bad('no se puede abrir');
  try
    Size := FileSeek(F, Int64(0), fsFromEnd);
    FileSeek(F, Int64(0), fsFromBeginning);
    { Uno más, para que también haya dónde apuntar si está vacío. }
    SetLength(Result, Size + 1);
    Done := 0;
    while Done < Size do
    begin
      Step := Size - Done;
      if Step > 1 shl 26 then Step := 1 shl 26;
      Step := FileRead(F, Result[Done], Step);
      if Step <= 0 then Bad('no se puede leer');
      Done := Done + Step;
    end;
  finally
    FileClose(F);
  end;
end;

{ Tal cual, sin que se cambie la codificación. }
procedure Print(const S: AnsiString);
begin
  FileWrite(StdOutputHandle, S[1], Length(S));
end;

function Review(const Path: AnsiString; Brief: Boolean): Integer;
var
  C: TChecker;
  Data: TBytes;
  I: Integer;
begin
  C := Default(TChecker);
  try
    Data := Load(Path);
    C.Check(@Data[0], Length(Data) - 1);
  except
    on E: Exception do
    begin
      Print('mal: ' + Path + ': ' + E.Message + LineEnding);
      Exit(1);
    end;
  end;
  Result := 0;
  if Length(C.Notes) > 0 then
  begin
    Result := 2;
    Print('raro: ' + Path + ': ' + C.Notes[0] + LineEnding);
    if not Brief then for I := 1 to High(C.Notes) do Print('  aviso: ' + C.Notes[I] + LineEnding);
  end
  else Print('bien: ' + Path + LineEnding);
  if not Brief then Print(C.Summary);
end;

var
  I, First, Worst, One: Integer;
  {$ifdef windows} Page: UINT; {$endif}
begin
  MakeTable;
  First := 1;
  if ParamStr(1) = '-b' then First := 2;
  if First > ParamCount then
  begin
    Print('uso: revisor [-b] archivo.edil ...' + LineEnding);
    Halt(3);
  end;
  {$ifdef windows}
  Page := GetConsoleOutputCP;
  if Page <> 0 then SetConsoleOutputCP(CP_UTF8);
  {$endif}
  Worst := 0;
  for I := First to ParamCount do
  begin
    One := Review(ParamStr(I), First = 2);
    { Un archivo no válido pesa más que uno raro. }
    if (Worst = 0) or (One = 1) then Worst := One;
  end;
  {$ifdef windows}
  if Page <> 0 then SetConsoleOutputCP(Page);
  {$endif}
  Halt(Worst);
end.
