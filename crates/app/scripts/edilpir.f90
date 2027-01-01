! Lo que puede hacer un script de Edilpir, en Fortran. Metros, segundos y grados. El eje Y va
! hacia arriba. Cada cosa está explicada en edilpir.h, donde se llama igual.
!
! Un script escribe las que le hagan falta de estas:
!
!     subroutine al_empezar(yo)
!     subroutine al_actualizar(yo, segundos)
!     subroutine al_tocar(yo, quien)
!
! con «use edilpir» dentro, `integer, intent(in)` para los objetos y `real, intent(in)` para
! los segundos.
module edilpir
  use, intrinsic :: iso_c_binding
  implicit none
  private :: c_decir, c_buscar, c_nombre, c_memoria, largo_de, con_final

  ! Un punto, o tres medidas.
  type, bind(c) :: punto
    real(c_float) :: x = 0, y = 0, z = 0
  end type

  integer, parameter :: ESPACIO = 32, INTRO = 256, MAYUS = 257, ARRIBA = 258, ABAJO = 259
  integer, parameter :: IZQUIERDA = 260, DERECHA = 261, BOTON = 262

  interface
    type(punto) function posicion(o) bind(c)
      import :: punto
      integer, value :: o
    end function
    type(punto) function giro(o) bind(c)
      import :: punto
      integer, value :: o
    end function
    type(punto) function tamano(o) bind(c)
      import :: punto
      integer, value :: o
    end function
    subroutine poner(o, x, y, z) bind(c)
      integer, value :: o
      real, value :: x, y, z
    end subroutine
    subroutine poner_giro(o, x, y, z) bind(c)
      integer, value :: o
      real, value :: x, y, z
    end subroutine
    subroutine poner_tamano(o, x, y, z) bind(c)
      integer, value :: o
      real, value :: x, y, z
    end subroutine
    subroutine mover(o, x, y, z) bind(c)
      integer, value :: o
      real, value :: x, y, z
    end subroutine
    subroutine girar(o, x, y, z) bind(c)
      integer, value :: o
      real, value :: x, y, z
    end subroutine
    subroutine avanzar(o, metros) bind(c)
      integer, value :: o
      real, value :: metros
    end subroutine
    subroutine mirar_a(o, p) bind(c)
      import :: punto
      integer, value :: o
      type(punto), value :: p
    end subroutine

    integer function jugador() bind(c)
    end function
    subroutine colorear(o, rojo, verde, azul) bind(c)
      integer, value :: o
      real, value :: rojo, verde, azul
    end subroutine
    subroutine brillar(o, cuanto) bind(c)
      integer, value :: o
      real, value :: cuanto
    end subroutine
    integer function copiar(o) bind(c)
      integer, value :: o
    end function
    subroutine borrar(o) bind(c)
      integer, value :: o
    end subroutine

    real function distancia(a, b) bind(c)
      integer, value :: a, b
    end function
    real function tiempo() bind(c)
    end function
    real function azar(desde, hasta) bind(c)
      real, value :: desde, hasta
    end function
    real function raton_x() bind(c)
    end function
    real function raton_y() bind(c)
    end function

    subroutine saltar(metros) bind(c)
      real, value :: metros
    end subroutine
    subroutine empujar(o, x, y, z) bind(c)
      integer, value :: o
      real, value :: x, y, z
    end subroutine
    subroutine puntos(cuantos) bind(c)
      real, value :: cuantos
    end subroutine
    real function puntos_total() bind(c)
    end function
    subroutine ganar() bind(c)
    end subroutine
    subroutine perder() bind(c)
    end subroutine
    subroutine sonar(hercios, segundos) bind(c)
      real, value :: hercios, segundos
    end subroutine

    ! Lo que no es igual en los dos lenguajes: sí o no, y los textos.
    logical(c_bool) function c_existe(o) bind(c, name='existe')
      import :: c_bool
      integer, value :: o
    end function
    logical(c_bool) function c_visible(o) bind(c, name='visible')
      import :: c_bool
      integer, value :: o
    end function
    subroutine c_mostrar(o, si) bind(c, name='mostrar')
      import :: c_bool
      integer, value :: o
      logical(c_bool), value :: si
    end subroutine
    logical(c_bool) function c_se_tocan(a, b) bind(c, name='se_tocan')
      import :: c_bool
      integer, value :: a, b
    end function
    logical(c_bool) function c_hay_paso(desde, hasta) bind(c, name='hay_paso')
      import :: c_bool, punto
      type(punto), value :: desde, hasta
    end function
    logical(c_bool) function c_tecla(cual) bind(c, name='tecla')
      import :: c_bool
      integer, value :: cual
    end function
    logical(c_bool) function c_tecla_pulsada(cual) bind(c, name='tecla_pulsada')
      import :: c_bool
      integer, value :: cual
    end function
    logical(c_bool) function c_en_suelo() bind(c, name='en_suelo')
      import :: c_bool
    end function
    type(c_ptr) function c_memoria(o) bind(c, name='memoria')
      import :: c_ptr
      integer, value :: o
    end function
    type(c_ptr) function c_nombre(o) bind(c, name='nombre')
      import :: c_ptr
      integer, value :: o
    end function
    integer function c_buscar(como) bind(c, name='buscar')
      import :: c_char
      character(kind=c_char), intent(in) :: como(*)
    end function
    subroutine c_decir(en_pantalla, texto, largo, cuantos, a, b) bind(c, name='edilpir_decir')
      import :: c_char
      integer, value :: en_pantalla, largo, cuantos
      character(kind=c_char), intent(in) :: texto(*)
      real, value :: a, b
    end subroutine
  end interface

  ! Una tecla se escribe con su letra, 'W', o con su nombre, ESPACIO.
  interface tecla
    module procedure tecla_letra, tecla_numero
  end interface
  interface tecla_pulsada
    module procedure pulsada_letra, pulsada_numero
  end interface

contains

  logical function existe(o)
    integer, intent(in) :: o
    existe = c_existe(o)
  end function

  logical function visible(o)
    integer, intent(in) :: o
    visible = c_visible(o)
  end function

  subroutine mostrar(o, si)
    integer, intent(in) :: o
    logical, intent(in) :: si
    call c_mostrar(o, logical(si, c_bool))
  end subroutine

  logical function se_tocan(a, b)
    integer, intent(in) :: a, b
    se_tocan = c_se_tocan(a, b)
  end function

  logical function hay_paso(desde, hasta)
    type(punto), intent(in) :: desde, hasta
    hay_paso = c_hay_paso(desde, hasta)
  end function

  logical function en_suelo()
    en_suelo = c_en_suelo()
  end function

  logical function tecla_letra(cual)
    character, intent(in) :: cual
    tecla_letra = c_tecla(iachar(cual))
  end function

  logical function tecla_numero(cual)
    integer, intent(in) :: cual
    tecla_numero = c_tecla(cual)
  end function

  logical function pulsada_letra(cual)
    character, intent(in) :: cual
    pulsada_letra = c_tecla_pulsada(iachar(cual))
  end function

  logical function pulsada_numero(cual)
    integer, intent(in) :: cual
    pulsada_numero = c_tecla_pulsada(cual)
  end function

  ! Dieciséis números de cada objeto, que empiezan en 0. Se usa así:
  !     real, pointer :: m(:)
  !     m => memoria(yo)
  function memoria(o) result(m)
    integer, intent(in) :: o
    real, pointer :: m(:)
    call c_f_pointer(c_memoria(o), m, [16])
  end function

  integer function buscar(como)
    character(*), intent(in) :: como
    buscar = c_buscar(con_final(como))
  end function

  function nombre(o) result(texto)
    integer, intent(in) :: o
    character(:), allocatable :: texto
    character(kind=c_char), pointer :: letras(:)
    integer :: i, n
    n = largo_de(c_nombre(o))
    call c_f_pointer(c_nombre(o), letras, [n + 1])
    allocate (character(n) :: texto)
    do i = 1, n
      texto(i:i) = letras(i)
    end do
  end function

  ! Los números van detrás del texto, o donde haya un «%g».
  subroutine mensaje(texto, a, b)
    character(*), intent(in) :: texto
    real, intent(in), optional :: a, b
    call decir(1, texto, a, b)
  end subroutine

  subroutine escribir(texto, a, b)
    character(*), intent(in) :: texto
    real, intent(in), optional :: a, b
    call decir(0, texto, a, b)
  end subroutine

  subroutine decir(en_pantalla, texto, a, b)
    integer, intent(in) :: en_pantalla
    character(*), intent(in) :: texto
    real, intent(in), optional :: a, b
    integer :: cuantos
    real :: uno, dos
    cuantos = 0
    uno = 0
    dos = 0
    if (present(a)) then
      cuantos = 1
      uno = a
      if (present(b)) then
        cuantos = 2
        dos = b
      end if
    end if
    call c_decir(en_pantalla, texto, len(texto), cuantos, uno, dos)
  end subroutine

  integer function largo_de(p)
    type(c_ptr), intent(in) :: p
    character(kind=c_char), pointer :: letras(:)
    call c_f_pointer(p, letras, [1024])
    largo_de = 0
    do while (largo_de < 1023)
      if (letras(largo_de + 1) == c_null_char) exit
      largo_de = largo_de + 1
    end do
  end function

  function con_final(texto) result(letras)
    character(*), intent(in) :: texto
    character(kind=c_char) :: letras(len(texto) + 1)
    integer :: i
    do i = 1, len(texto)
      letras(i) = texto(i:i)
    end do
    letras(len(texto) + 1) = c_null_char
  end function
end module
